defmodule SalixAgent.Tools.HomeWidgets do
  @moduledoc """
  Router and Worker tools for Comma Home Spaces and Home Widgets.

  Router chat has full management authority over all HomeSpaces and HomeWidgets
  in the workspace (list, create, update, reorder, delete non-default spaces;
  list, pin, update, move, resize, remove, and read persistent records of widgets).
  Deleting a non-default HomeSpace moves its widgets to the default HomeSpace.
  Workers have read access plus `home.widget.pin` and `home.widget.update`.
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
            "Optional existing working placeholder or pinned non-builtin HomeWidget ID to fill or replace in place (atomically writes ui_ref/title and transitions phase to \"pinned\" while preserving locked space_id and grid placement)."
        },
        "target_widget_id" => %{
          "type" => "string",
          "description" =>
            "Alias for widget_id: existing working placeholder or pinned non-builtin HomeWidget ID to fill or replace in place."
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
          "enum" => ["small", "medium", "large"],
          "description" =>
            "Initial card size: \"small\" (1x1 square, ~154x154), \"medium\" (2x1 wide card, ~320x154), or \"large\" (2x2 large square, ~320x320). Legacy \"regular\" aliases \"small\". Default \"small\"."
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
        },
        "base_view_rev" => %{
          "type" => "integer",
          "description" =>
            "Expected view_rev when replacing an existing widget in place (prevents overwriting concurrent edits)."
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
        "size" => %{"type" => "string", "enum" => ["small", "medium", "large"]},
        "space_id" => %{"type" => "string", "description" => "Move widget to another HomeSpace."},
        "sort_order" => %{"type" => "integer", "description" => "Updated row sort order."},
        "col" => %{
          "type" => "integer",
          "enum" => [0, 1],
          "description" => "Column index (0 or 1) for small (1x1) widgets."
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
        with :ok <- authorize_worker_source_refs(args, ctx) do
          if is_binary(widget_id) do
            with {:ok, authorized_widget, auth_mode} <-
                   authorize_widget_write_with_mode(
                     workspace_id,
                     widget_id,
                     ctx,
                     allow_sealed_content_only?: content_only_widget_mutation?(args)
                   ) do
              if auth_mode == :content_only do
                has_content_update? =
                  Map.has_key?(args, "ui_ref") or Map.has_key?(args, "ui_payload") or
                    is_map(vfs_payload)

                raw_patch =
                  build_content_only_update_patch(args, authorized_widget,
                    workspace_id: workspace_id,
                    ui_payload: vfs_payload
                  )
                  |> then(fn patch ->
                    if has_content_update?,
                      do: Map.merge(patch, content_provenance_attrs(ctx, widget_id)),
                      else: patch
                  end)

                with {:ok, patch} <- fence_authorized_revision(raw_patch, authorized_widget),
                     {:ok, widget} <- HomeWidgets.update(workspace_id, widget_id, patch) do
                  {:ok, widget, nil}
                end
              else
                effective_payload = maybe_default_bound_ui_payload(vfs_payload, args)

                raw_fill_attrs =
                  args
                  |> Map.take(
                    ~w(title icon phase ui_ref loop_id schedule_id owns_source state_json base_view_rev expected_revision)
                  )
                  |> Map.put("require_known_ui_ref", true)
                  |> Map.merge(content_provenance_attrs(ctx, widget_id))
                  |> maybe_put_ui_payload(effective_payload)

                with {:ok, fill_attrs} <-
                       fence_authorized_revision(raw_fill_attrs, authorized_widget),
                     {:ok, widget} <-
                       HomeWidgets.pin_working_placeholder(workspace_id, widget_id, fill_attrs) do
                  {:ok, widget, nil}
                end
              end
            end
          else
            if ambiguous_home_widget_refresh_pin?(args, ctx) do
              {:error, :ambiguous_target_widget}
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
          end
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
            "when" => "$size!=small"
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

  @widget_action_reply_re ~r/\bwidget_action\s*:\s*reply\b/i
  @widget_id_re ~r/^hwg_[A-Za-z0-9_-]{16,36}$/

  @doc false
  @spec resolve_implicit_target_widget_ids(map() | nil) :: [String.t()]
  def resolve_implicit_target_widget_ids(ctx) when is_map(ctx) do
    if worker_role?(ctx) do
      # Workers NEVER scan turn_text/user_message/input_text/attached_texts or bare ctx[:target_widget_id].
      # Only server-sealed trusted_origin fields on agent_task or home_widget_refresh are trusted.
      sealed_worker_target_widget_ids(ctx, nil)
    else
      direct_list =
        (Map.get(ctx, :target_widget_ids) || Map.get(ctx, "target_widget_ids") || [])
        |> List.wrap()
        |> Enum.map(&valid_widget_id/1)
        |> Enum.reject(&is_nil/1)

      direct_single =
        valid_widget_id(
          Map.get(ctx, :target_widget_id) || Map.get(ctx, "target_widget_id") ||
            Map.get(ctx, :widget_id) || Map.get(ctx, "widget_id") ||
            Map.get(ctx, :home_widget_id) || Map.get(ctx, "home_widget_id")
        )

      origin_ids = router_target_widget_ids_from_origins(ctx)

      text_ids =
        if router_text_scannable?(ctx) do
          target_widget_ids_from_texts(ctx_text_entries(ctx))
        else
          []
        end

      (direct_list ++ List.wrap(direct_single) ++ origin_ids ++ text_ids)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
    end
  end

  def resolve_implicit_target_widget_ids(_ctx), do: []

  @doc false
  @spec resolve_sealed_worker_widget_target(map() | nil, String.t() | nil) ::
          {:ok, String.t(), :full | :content_only} | :none
  def resolve_sealed_worker_widget_target(ctx, task_conv_id \\ nil)

  def resolve_sealed_worker_widget_target(ctx, task_conv_id) when is_map(ctx) do
    matching_origins =
      ctx
      |> all_ctx_origins()
      |> Enum.filter(fn origin ->
        sealed_worker_origin?(origin, task_conv_id) and
          not is_nil(valid_widget_id(origin["target_widget_id"] || origin["home_widget_id"]))
      end)

    ids =
      matching_origins
      |> Enum.map(fn origin ->
        valid_widget_id(origin["target_widget_id"] || origin["home_widget_id"])
      end)
      |> Enum.uniq()

    case ids do
      [single_id] ->
        mode =
          if Enum.any?(matching_origins, &(&1["home_widget_write_mode"] == "content_only")),
            do: :content_only,
            else: :full

        {:ok, single_id, mode}

      _ ->
        :none
    end
  end

  def resolve_sealed_worker_widget_target(_ctx, _task_conv_id), do: :none

  @doc false
  @spec sealed_worker_target_widget_id(map() | nil, String.t() | nil) :: String.t() | nil
  def sealed_worker_target_widget_id(ctx, task_conv_id \\ nil)

  def sealed_worker_target_widget_id(ctx, task_conv_id) when is_map(ctx) do
    case resolve_sealed_worker_widget_target(ctx, task_conv_id) do
      {:ok, single, _mode} -> single
      :none -> nil
    end
  end

  def sealed_worker_target_widget_id(_ctx, _task_conv_id), do: nil

  @doc false
  @spec home_widget_context?(map() | nil) :: boolean()
  def home_widget_context?(ctx) when is_map(ctx) do
    resolve_implicit_target_widget_ids(ctx) != [] or
      (not worker_role?(ctx) and widget_reply_marker_in_ctx?(ctx))
  end

  def home_widget_context?(_ctx), do: false

  @doc false
  @spec resolve_pin_target_widget_id(String.t(), map() | nil, map() | nil) :: String.t() | nil
  def resolve_pin_target_widget_id(workspace_id, args, ctx) do
    case explicit_target_widget_id(args) do
      id when is_binary(id) ->
        id

      nil ->
        if worker_role?(ctx) do
          task_id =
            case resolve_worker_scope(ctx) do
              {:ok, %{task: task}} -> task
              _ -> nil
            end

          case resolve_sealed_worker_widget_target(ctx, task_id) do
            {:ok, id, _mode} -> id
            :none -> nil
          end
        else
          case resolve_implicit_target_widget_ids(ctx) do
            [id] ->
              case HomeWidgets.get(workspace_id, id) do
                {:ok, %{"phase" => phase, "kind" => kind}}
                when phase in ["working", "pinned"] and kind != "builtin" ->
                  id

                _ ->
                  nil
              end

            _ ->
              nil
          end
        end
    end
  end

  @doc false
  @spec ambiguous_home_widget_refresh_pin?(map() | nil, map() | nil) :: boolean()
  def ambiguous_home_widget_refresh_pin?(args, ctx) when is_map(ctx) do
    is_nil(explicit_target_widget_id(args)) and
      not worker_role?(ctx) and
      ctx
      |> home_widget_refresh_origin_target_ids()
      |> length() > 1
  end

  def ambiguous_home_widget_refresh_pin?(_args, _ctx), do: false

  defp home_widget_refresh_origin_target_ids(ctx) do
    origins =
      case Map.get(ctx, :trusted_origins) || Map.get(ctx, "trusted_origins") do
        list when is_list(list) -> list
        _ -> []
      end

    origins
    |> Enum.filter(fn
      %{"home_widget_refresh" => true} -> true
      _ -> false
    end)
    |> Enum.map(&present_string(&1["target_widget_id"]))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp explicit_target_widget_id(args) when is_map(args) do
    present_string(
      Map.get(args, "widget_id") || Map.get(args, :widget_id) ||
        Map.get(args, "target_widget_id") || Map.get(args, :target_widget_id)
    )
  end

  defp explicit_target_widget_id(_args), do: nil

  defp worker_role?(ctx) when is_map(ctx) do
    Map.get(ctx, :role) == "worker" or Map.get(ctx, "role") == "worker"
  end

  defp worker_role?(_ctx), do: false

  defp all_ctx_origins(ctx) when is_map(ctx) do
    raw_trusted = Map.get(ctx, :trusted_origins) || Map.get(ctx, "trusted_origins") || []
    trusted = if is_map(raw_trusted), do: Map.values(raw_trusted), else: List.wrap(raw_trusted)

    ([
       ActingPerson.origin(ctx),
       Map.get(ctx, :origin) || Map.get(ctx, "origin")
     ] ++ trusted)
    |> Enum.filter(&is_map/1)
  end

  @doc false
  @spec sealed_home_widget_refresh_origin(map() | nil, String.t() | nil) :: map() | nil
  def sealed_home_widget_refresh_origin(ctx, target_widget_id)
      when is_map(ctx) and is_binary(target_widget_id) and target_widget_id != "" do
    acting_origin = ActingPerson.origin(ctx) || %{}
    acting_conv_id = present_string(acting_origin["conversation_id"])

    human_chat_override? =
      internal_human_widget_origin?(acting_origin) and is_binary(acting_conv_id)

    if human_chat_override? do
      nil
    else
      ctx
      |> all_ctx_origins()
      |> Enum.find(&home_widget_refresh_origin_for_widget?(&1, target_widget_id))
    end
  end

  def sealed_home_widget_refresh_origin(_ctx, _target_widget_id), do: nil

  @doc false
  @spec content_provenance_attrs(map() | nil, String.t() | nil) :: map()
  def content_provenance_attrs(ctx, target_widget_id) when is_map(ctx) do
    acting_origin = ActingPerson.origin(ctx) || %{}
    acting_conv_id = present_string(acting_origin["conversation_id"])

    if is_binary(target_widget_id) and target_widget_id != "" do
      sealed_refresh_origin = sealed_home_widget_refresh_origin(ctx, target_widget_id)
      matched_refresh_msg_id = matched_widget_refresh_source_message_id(ctx, target_widget_id)

      human_chat_override? =
        internal_human_widget_origin?(acting_origin) and is_binary(acting_conv_id)

      if not human_chat_override? and
           (is_map(sealed_refresh_origin) or is_binary(matched_refresh_msg_id)) do
        %{
          "content_origin" => "widget_refresh",
          "source_conversation_id" => nil,
          "source_message_id" =>
            matched_refresh_msg_id || "widget_refresh:#{target_widget_id}:refresh"
        }
      else
        %{
          "content_origin" => "user_edit",
          "source_conversation_id" => acting_conv_id,
          "source_message_id" => ActingPerson.source_message_id(ctx)
        }
      end
    else
      %{
        "source_conversation_id" => acting_conv_id,
        "source_message_id" => ActingPerson.source_message_id(ctx)
      }
    end
  end

  def content_provenance_attrs(_ctx, _target_widget_id),
    do: %{"source_conversation_id" => nil, "source_message_id" => nil}

  defp home_widget_refresh_origin_for_widget?(origin, target_widget_id)
       when is_map(origin) and is_binary(target_widget_id) and target_widget_id != "" do
    provider = origin["provider"]
    origin_target = present_string(origin["target_widget_id"] || origin["home_widget_id"])

    origin["home_widget_refresh"] == true and
      (is_nil(provider) or provider in ["internal", "schedule"]) and
      (is_nil(origin_target) or origin_target == target_widget_id)
  end

  defp home_widget_refresh_origin_for_widget?(_, _), do: false

  defp matched_widget_refresh_source_message_id(ctx, target_widget_id)
       when is_map(ctx) and is_binary(target_widget_id) and target_widget_id != "" do
    prefix = "widget_refresh:#{target_widget_id}:"

    origin_source_ids =
      ctx
      |> all_ctx_origins()
      |> Enum.map(& &1["source_message_id"])

    candidates =
      [ActingPerson.source_message_id(ctx)] ++
        List.wrap(
          Map.get(ctx, :trusted_origin_source_message_ids) ||
            Map.get(ctx, "trusted_origin_source_message_ids")
        ) ++
        List.wrap(Map.get(ctx, :source_message_ids) || Map.get(ctx, "source_message_ids")) ++
        List.wrap(
          Map.get(ctx, :activation_source_message_ids) ||
            Map.get(ctx, "activation_source_message_ids")
        ) ++
        origin_source_ids

    Enum.find(candidates, fn
      id when is_binary(id) -> String.starts_with?(id, prefix)
      _ -> false
    end)
  end

  defp matched_widget_refresh_source_message_id(_, _), do: nil

  defp sealed_worker_target_widget_ids(ctx, task_conv_id) when is_map(ctx) do
    ctx
    |> all_ctx_origins()
    |> Enum.filter(&sealed_worker_origin?(&1, task_conv_id))
    |> Enum.map(fn origin ->
      valid_widget_id(origin["target_widget_id"] || origin["home_widget_id"])
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc false
  @spec internal_human_widget_origin?(map() | term()) :: boolean()
  def internal_human_widget_origin?(origin) when is_map(origin) do
    provider = origin["provider"]

    provider != "loop" and
      origin["home_widget_refresh"] != true and
      (is_nil(provider) or provider == "internal") and
      origin["conversation_kind"] != "agent_task" and
      origin["source_actor_type"] not in ["agent", "bot", "system", "worker"]
  end

  def internal_human_widget_origin?(_origin), do: false

  defp sealed_worker_origin?(origin, task_conv_id) when is_map(origin) do
    provider = origin["provider"]

    widget_refresh_match? =
      origin["home_widget_refresh"] == true or
        origin["source"] == "home_widget_refresh" or
        origin["widget_action"] == "refresh"

    cond do
      provider == "loop" ->
        false

      widget_refresh_match? and (is_nil(provider) or provider in ["internal", "schedule"]) ->
        true

      (is_nil(provider) or provider == "internal") and
        origin["conversation_kind"] == "agent_task" and
          (is_nil(task_conv_id) or task_conv_id == "" or
             origin["conversation_id"] == task_conv_id) ->
        true

      true ->
        false
    end
  end

  defp sealed_worker_origin?(_origin, _task_conv_id), do: false

  defp router_target_widget_ids_from_origins(ctx) when is_map(ctx) do
    ctx
    |> all_ctx_origins()
    |> Enum.flat_map(&router_target_widget_ids_from_origin/1)
    |> Enum.uniq()
  end

  defp router_target_widget_ids_from_origin(origin) when is_map(origin) do
    provider = origin["provider"]

    cond do
      provider == "loop" ->
        []

      origin["home_widget_refresh"] == true and
          (is_nil(provider) or provider in ["internal", "schedule"]) ->
        List.wrap(valid_widget_id(origin["target_widget_id"]))

      is_binary(provider) and provider != "internal" ->
        []

      true ->
        direct_list =
          (origin["target_widget_ids"] || [])
          |> List.wrap()
          |> Enum.map(&valid_widget_id/1)
          |> Enum.reject(&is_nil/1)

        direct_single =
          valid_widget_id(
            origin["target_widget_id"] || origin["widget_id"] || origin["home_widget_id"]
          )

        text_ids =
          if internal_human_widget_origin?(origin) do
            target_widget_ids_from_texts(origin_text_entries(origin))
          else
            []
          end

        (direct_list ++ List.wrap(direct_single) ++ text_ids) |> Enum.uniq()
    end
  end

  defp router_target_widget_ids_from_origin(_origin), do: []

  defp router_text_scannable?(ctx) when is_map(ctx) do
    has_origin_keys? =
      Enum.any?(
        [:trusted_origins, "trusted_origins", :origin, "origin", :acting, "acting"],
        &Map.has_key?(ctx, &1)
      )

    if not has_origin_keys? do
      true
    else
      ctx
      |> all_ctx_origins()
      |> Enum.any?(&internal_human_widget_origin?/1)
    end
  end

  defp ctx_text_entries(ctx) do
    List.wrap(Map.get(ctx, :attached_texts) || Map.get(ctx, "attached_texts")) ++
      List.wrap(Map.get(ctx, :texts) || Map.get(ctx, "texts")) ++
      [
        Map.get(ctx, :user_message) || Map.get(ctx, "user_message"),
        Map.get(ctx, :input_text) || Map.get(ctx, "input_text"),
        Map.get(ctx, :turn_text) || Map.get(ctx, "turn_text")
      ]
  end

  defp origin_text_entries(origin) do
    List.wrap(origin["attached_texts"]) ++
      List.wrap(origin["texts"]) ++
      [origin["command"], origin["text"], origin["message_text"]]
  end

  defp target_widget_ids_from_texts(texts) when is_list(texts) do
    texts
    |> Enum.flat_map(fn entry ->
      case extract_entry_text(entry) do
        text when is_binary(text) ->
          HomeWidgets.extract_target_widget_ids_from_content(text)

        _ ->
          []
      end
    end)
    |> Enum.uniq()
  end

  defp widget_reply_marker_in_ctx?(ctx) when is_map(ctx) do
    text_entries = if router_text_scannable?(ctx), do: ctx_text_entries(ctx), else: []

    entries =
      text_entries ++
        origin_entries_for_reply(ActingPerson.origin(ctx)) ++
        origin_entries_for_reply(Map.get(ctx, :origin) || Map.get(ctx, "origin")) ++
        trusted_origin_entries_for_reply(ctx)

    Enum.any?(entries, &widget_reply_entry?/1)
  end

  defp origin_entries_for_reply(origin) when is_map(origin) do
    provider = origin["provider"]

    cond do
      provider == "loop" or (is_binary(provider) and provider != "internal") ->
        []

      origin["source"] == "home_widget" or origin["widget_action"] == "reply" ->
        [origin]

      origin["conversation_kind"] != "agent_task" ->
        origin_text_entries(origin)

      true ->
        []
    end
  end

  defp origin_entries_for_reply(_), do: []

  defp trusted_origin_entries_for_reply(ctx) do
    raw = Map.get(ctx, :trusted_origins) || Map.get(ctx, "trusted_origins") || []
    origins = if is_map(raw), do: Map.values(raw), else: List.wrap(raw)
    Enum.flat_map(origins, &origin_entries_for_reply/1)
  end

  defp widget_reply_entry?(%{"source" => "home_widget"}), do: true
  defp widget_reply_entry?(%{source: "home_widget"}), do: true
  defp widget_reply_entry?(%{"widget_action" => "reply"}), do: true
  defp widget_reply_entry?(%{widget_action: "reply"}), do: true

  defp widget_reply_entry?(entry) do
    case extract_entry_text(entry) do
      text when is_binary(text) ->
        String.contains?(text, "widget_action") and Regex.match?(@widget_action_reply_re, text)

      _ ->
        false
    end
  end

  defp extract_entry_text(text) when is_binary(text), do: text
  defp extract_entry_text(%{"text" => text}) when is_binary(text), do: text
  defp extract_entry_text(%{text: text}) when is_binary(text), do: text
  defp extract_entry_text(_), do: nil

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
         {:ok, authorized_widget} <-
           authorize_widget_write(
             workspace_id,
             widget_id,
             ctx,
             allow_sealed_content_only?: content_only_widget_mutation?(args)
           ),
         :ok <- authorize_worker_source_refs(args, ctx),
         vfs_payload <- resolve_vfs_ui_payload(ctx, args["ui_ref"]),
         raw_patch <-
           args
           |> Map.take(
             ~w(title icon phase size space_id sort_order col ui_ref loop_id schedule_id owns_source state_json base_view_rev expected_revision)
           )
           |> Map.put("require_known_ui_ref", true)
           |> maybe_put_ui_payload(vfs_payload)
           |> then(fn patch ->
             if Map.has_key?(args, "ui_ref") or Map.has_key?(args, "ui_payload") do
               Map.merge(patch, content_provenance_attrs(ctx, widget_id))
             else
               patch
             end
           end),
         {:ok, patch} <- fence_authorized_revision(raw_patch, authorized_widget),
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
         :ok <- if(worker_role?(ctx), do: {:error, :forbidden}, else: :ok),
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

  @doc false
  @spec fence_authorized_revision(map(), map() | nil) ::
          {:ok, map()} | {:error, {:conflict, map()}}
  def fence_authorized_revision(attrs, nil) when is_map(attrs), do: {:ok, attrs}

  def fence_authorized_revision(attrs, %{"revision" => rev} = authorized_widget)
      when is_map(attrs) and is_integer(rev) and rev >= 1 do
    case Map.get(attrs, "expected_revision") do
      nil ->
        {:ok, Map.put(attrs, "expected_revision", rev)}

      ^rev ->
        {:ok, attrs}

      other when is_integer(other) ->
        {:error, {:conflict, authorized_widget}}

      _non_integer ->
        {:ok, attrs}
    end
  end

  def fence_authorized_revision(attrs, _widget) when is_map(attrs), do: {:ok, attrs}

  @non_content_widget_mutation_keys MapSet.new([
                                      "loop_id",
                                      :loop_id,
                                      "schedule_id",
                                      :schedule_id,
                                      "owns_source",
                                      :owns_source,
                                      "space_id",
                                      :space_id,
                                      "sort_order",
                                      :sort_order,
                                      "col",
                                      :col,
                                      "size",
                                      :size,
                                      "phase",
                                      :phase,
                                      "kind",
                                      :kind,
                                      "builtin_type",
                                      :builtin_type,
                                      "source_conversation_id",
                                      :source_conversation_id,
                                      "source_message_id",
                                      :source_message_id
                                    ])

  @doc false
  def content_only_widget_mutation?(attrs) when is_map(attrs) do
    not Enum.any?(Map.keys(attrs), &MapSet.member?(@non_content_widget_mutation_keys, &1))
  end

  def content_only_widget_mutation?(_attrs), do: true

  @content_only_update_allowed_keys ~w(title icon ui_ref state_json base_view_rev expected_revision)

  @doc false
  @spec build_content_only_update_patch(map(), map() | nil, keyword()) :: map()
  def build_content_only_update_patch(args, authorized_widget, opts \\ [])
      when is_map(args) and is_list(opts) do
    patch =
      args
      |> Map.take(@content_only_update_allowed_keys)
      |> then(fn map ->
        if Map.has_key?(map, "ui_ref") and is_nil(Map.get(map, "ui_ref")),
          do: Map.delete(map, "ui_ref"),
          else: map
      end)
      |> then(fn map ->
        case Keyword.get(opts, :ui_ref) do
          ref when is_binary(ref) and ref != "" -> Map.put(map, "ui_ref", ref)
          _ -> map
        end
      end)
      |> merge_content_only_state_json(authorized_widget)
      |> maybe_derive_content_only_title(opts)

    patch =
      if Keyword.get(opts, :require_known_ui_ref, false) or Map.has_key?(patch, "ui_ref") do
        Map.put(patch, "require_known_ui_ref", true)
      else
        patch
      end

    case Keyword.get(opts, :ui_payload) do
      nil -> patch
      payload -> maybe_put_ui_payload(patch, payload)
    end
  end

  defp merge_content_only_state_json(patch, authorized_widget) do
    case Map.get(patch, "state_json") do
      extra_state when is_map(extra_state) ->
        existing_state =
          case authorized_widget do
            %{"state_json" => state} when is_map(state) -> Map.delete(state, "owns_source")
            _ -> %{}
          end

        Map.put(patch, "state_json", Map.merge(existing_state, extra_state))

      _ ->
        patch
    end
  end

  defp maybe_derive_content_only_title(patch, opts) do
    title_omitted? = not Map.has_key?(patch, "title") or is_nil(Map.get(patch, "title"))

    if title_omitted? do
      view_payload =
        case Keyword.get(opts, :ui_payload) do
          payload when is_map(payload) ->
            payload

          _ ->
            workspace_id = Keyword.get(opts, :workspace_id)
            ui_ref = Map.get(patch, "ui_ref")

            if is_binary(workspace_id) and workspace_id != "" and is_binary(ui_ref) and
                 ui_ref != "" do
              case HomeWidgets.get_ui_view(workspace_id, ui_ref) do
                {:ok, payload} when is_map(payload) -> payload
                _ -> nil
              end
            else
              nil
            end
        end

      case derive_title_from_ui_payload(view_payload) do
        title when is_binary(title) and title != "" -> Map.put(patch, "title", title)
        _ -> patch
      end
    else
      patch
    end
  end

  defp derive_title_from_ui_payload(ui_payload) when is_map(ui_payload) do
    cond do
      SalixStore.IntelligentUI.Compiler.cir_payload?(ui_payload) ->
        present_string(SalixStore.IntelligentUI.Compiler.extract_title(ui_payload))

      is_map(ui_payload["view"]) ->
        present_string(SalixStore.DynamicUIView.extract_title(ui_payload["view"]))

      is_binary(ui_payload["summary"]) and String.trim(ui_payload["summary"]) != "" ->
        String.slice(String.trim(ui_payload["summary"]), 0, 80)

      true ->
        nil
    end
  end

  defp derive_title_from_ui_payload(_), do: nil

  @doc false
  @spec authorize_widget_write(String.t(), String.t() | nil, map(), keyword()) ::
          {:ok, map() | nil} | {:error, term()}
  def authorize_widget_write(workspace_id, widget_id, ctx, opts \\ []) do
    case authorize_widget_write_with_mode(workspace_id, widget_id, ctx, opts) do
      {:ok, widget, _mode} -> {:ok, widget}
      {:error, _} = error -> error
    end
  end

  @doc false
  @spec authorize_widget_write_with_mode(String.t(), String.t() | nil, map(), keyword()) ::
          {:ok, map() | nil, :full | :content_only} | {:error, term()}
  def authorize_widget_write_with_mode(workspace_id, widget_id, ctx, opts \\ []) do
    if worker_role?(ctx) do
      if is_binary(widget_id) and widget_id != "" do
        with {:ok, scope} <- resolve_worker_scope(ctx) do
          case HomeWidgets.get(workspace_id, widget_id) do
            {:error, :not_found} ->
              {:error, :not_found}

            {:error, reason} ->
              {:error, reason}

            {:ok, %{"kind" => "builtin"}} ->
              {:error, :forbidden}

            {:ok, widget} ->
              authorize_worker_against_widget(workspace_id, widget_id, widget, scope, ctx, opts)
          end
        else
          :error -> {:error, :forbidden}
        end
      else
        {:error, :forbidden}
      end
    else
      {:ok, nil, :full}
    end
  end

  defp authorize_worker_against_widget(workspace_id, widget_id, widget, scope, ctx, opts) do
    allow_sealed_content_only? = Keyword.get(opts, :allow_sealed_content_only?, false) == true
    sealed = resolve_sealed_worker_widget_target(ctx, scope.task)

    with {:ok, live_loop} <- live_loop_for_widget(workspace_id, widget["loop_id"]),
         {:ok, live_sched} <- live_schedule_for_widget(widget["schedule_id"]) do
      cond do
        is_map(live_loop) ->
          cond do
            worker_owns_loop?(live_loop["id"], scope) ->
              {:ok, widget, :full}

            allow_sealed_content_only? and sealed == {:ok, widget_id, :content_only} ->
              {:ok, widget, :content_only}

            true ->
              {:error, :forbidden}
          end

        is_map(live_sched) ->
          cond do
            worker_owns_schedule?(live_sched["id"], scope) ->
              {:ok, widget, :full}

            allow_sealed_content_only? and sealed == {:ok, widget_id, :content_only} ->
              {:ok, widget, :content_only}

            true ->
              {:error, :forbidden}
          end

        sealed == {:ok, widget_id, :content_only} ->
          if allow_sealed_content_only?,
            do: {:ok, widget, :content_only},
            else: {:error, :forbidden}

        sealed == {:ok, widget_id, :full} ->
          {:ok, widget, :full}

        is_binary(scope.task) and scope.task != "" and
            (widget["source_conversation_id"] == scope.task or
               widget["source_loop_task_id"] == scope.task) ->
          {:ok, widget, :full}

        true ->
          {:error, :forbidden}
      end
    end
  end

  defp live_loop_for_widget(workspace_id, loop_id)
       when is_binary(workspace_id) and workspace_id != "" and is_binary(loop_id) and
              loop_id != "" do
    case SalixStore.Loops.get_group_owned(loop_id, workspace_id) do
      {:ok, %{"status" => status} = loop} when status in ["pending", "active", "paused"] ->
        {:ok, loop}

      {:ok, _ended} ->
        {:ok, nil}

      {:error, :not_found} ->
        {:ok, nil}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp live_loop_for_widget(_workspace_id, _loop_id), do: {:ok, nil}

  defp live_schedule_for_widget(sched_id) when is_binary(sched_id) and sched_id != "" do
    case SalixStore.Schedules.get(sched_id) do
      {:ok, %{"status" => status} = sched} when status in ["active", "paused"] ->
        {:ok, sched}

      {:ok, _other} ->
        {:ok, nil}

      {:error, :not_found} ->
        {:ok, nil}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp live_schedule_for_widget(_sched_id), do: {:ok, nil}

  @doc false
  @spec authorize_worker_source_refs(map(), map()) :: :ok | {:error, :forbidden}
  def authorize_worker_source_refs(attrs, ctx) when is_map(attrs) do
    if worker_role?(ctx) do
      kind = present_string(Map.get(attrs, "kind") || Map.get(attrs, :kind))

      builtin_type =
        present_string(Map.get(attrs, "builtin_type") || Map.get(attrs, :builtin_type))

      loop_id = present_string(Map.get(attrs, "loop_id") || Map.get(attrs, :loop_id))
      schedule_id = present_string(Map.get(attrs, "schedule_id") || Map.get(attrs, :schedule_id))

      cond do
        kind == "builtin" or is_binary(builtin_type) ->
          {:error, :forbidden}

        is_binary(loop_id) or is_binary(schedule_id) ->
          case resolve_worker_scope(ctx) do
            {:ok, scope} ->
              loop_ok? = is_nil(loop_id) or worker_owns_loop?(loop_id, scope)
              sched_ok? = is_nil(schedule_id) or worker_owns_schedule?(schedule_id, scope)

              if loop_ok? and sched_ok?, do: :ok, else: {:error, :forbidden}

            :error ->
              {:error, :forbidden}
          end

        true ->
          :ok
      end
    else
      :ok
    end
  end

  def authorize_worker_source_refs(_attrs, _ctx), do: :ok

  @doc false
  @spec resolve_worker_scope(map()) :: {:ok, map()} | :error
  def resolve_worker_scope(ctx) when is_map(ctx) do
    agent_id = present_string(Map.get(ctx, :agent_id) || Map.get(ctx, "agent_id"))

    session_id =
      present_string(
        Map.get(ctx, :session_id) || Map.get(ctx, "session_id") ||
          Map.get(ctx, :task_worker_session_id) || Map.get(ctx, "task_worker_session_id")
      )

    task_conv_id =
      present_string(Map.get(ctx, :task_conversation_id) || Map.get(ctx, "task_conversation_id"))

    if is_binary(agent_id) do
      normalized =
        ctx
        |> Map.put(:agent_id, agent_id)
        |> Map.put(:role, "worker")
        |> then(&if(is_binary(session_id), do: Map.put(&1, :session_id, session_id), else: &1))
        |> then(
          &if(is_binary(task_conv_id),
            do: Map.put(&1, :task_conversation_id, task_conv_id),
            else: &1
          )
        )

      case SalixAgent.Loops.scope(normalized) do
        {:ok, scope} -> {:ok, scope}
        _ -> :error
      end
    else
      :error
    end
  end

  def resolve_worker_scope(_ctx), do: :error

  defp worker_owns_loop?(loop_id, %{agent_id: agent_id} = scope)
       when is_binary(loop_id) and loop_id != "" and is_binary(agent_id) and agent_id != "" do
    case SalixAgent.Loops.fetch(scope, loop_id) do
      {:ok, loop} ->
        if is_nil(scope.task) do
          is_binary(scope.session_id) and scope.session_id != "" and
            loop["session_id"] == scope.session_id
        else
          true
        end

      _ ->
        false
    end
  end

  defp worker_owns_loop?(_loop_id, _scope), do: false

  defp worker_owns_schedule?(sched_id, %{agent_id: agent_id, session_id: session_id})
       when is_binary(sched_id) and sched_id != "" and is_binary(agent_id) and agent_id != "" and
              is_binary(session_id) and session_id != "" do
    case SalixStore.Schedules.get_agent_owned(sched_id, agent_id) do
      {:ok, %{"session_id" => ^session_id}} -> true
      _ -> false
    end
  end

  defp worker_owns_schedule?(_sched_id, _scope), do: false

  defp ensure_allowed(ctx, tool_name) do
    if SalixAgent.GuestPolicy.allowed_tool?(ctx, tool_name) and
         SalixAgent.HomeSpaces.allowed_tool?(ctx, tool_name) and
         SalixAgent.CollaborationPolicy.allowed_tool?(ctx, tool_name) do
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
           {:ok, payload} <- Jason.decode(body),
           true <- valid_vfs_ui_payload?(payload) do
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

  defp valid_vfs_ui_payload?(%{"view" => %{}}), do: true

  defp valid_vfs_ui_payload?(payload) when is_map(payload),
    do: SalixStore.IntelligentUI.Compiler.cir_payload?(payload)

  defp valid_vfs_ui_payload?(_), do: false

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
    ctx
    |> ctx_text_entries()
    |> Enum.find_value(fn entry ->
      case extract_entry_text(entry) do
        text when is_binary(text) ->
          case Regex.run(regex, text, capture: :all_but_first) do
            [val] -> present_string(val)
            _ -> nil
          end

        _ ->
          nil
      end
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

  defp encode_error({:conflict, latest}) when is_map(latest) do
    Jason.encode!(%{"error" => "conflict", "latest" => Map.delete(latest, "ui_payload")})
  end

  defp encode_error(reason) when is_binary(reason) or is_atom(reason) do
    Jason.encode!(%{"error" => to_string(reason)})
  end

  defp encode_error(reason) do
    Jason.encode!(%{"error" => inspect(reason)})
  end
end
