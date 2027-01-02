defmodule SalixStore.HomeWidgets do
  @moduledoc """
  Postgres data access for Comma Home Widgets (`home_widgets`) and persistent
  Widget Interaction Records (`home_widget_records`).

  Key architectural guarantees (spec §9.3 & §11):
  - Scoped by `workspace_id` (the workspace's canonical Salix Group ID).
  - `GET /home/layout` runs in 3 indexed queries (spaces, widgets, records): zero N+1.
  - User interaction records live in `home_widget_records` keyed by `(widget_id, key)`
    rather than `view_rev`, so live-editing a widget during chat never drops filled data.
  - `view_rev` versions widget content (`ui_ref`/`ui_payload`) independently of Placement
    (`space_id`, `sort_order`, `col`, `size`), so resizing while an Agent updates content
    never conflicts.
  - Bound Loop / Schedule runs atomically refresh `ui_ref` + `ui_payload` + `view_rev`
    in place via indexed partial lookups.
  """

  import Ecto.Query
  require Logger

  alias SalixStore.{DynamicUIView, HomeEvents, HomeSpaces, Loops, Repo, Schedules}

  @max_widgets_per_space 64
  @max_widgets_per_workspace HomeSpaces.max_spaces_per_workspace() * @max_widgets_per_space
  @max_agent_widgets_per_turn 3
  @max_title_chars 200
  @max_icon_chars 64
  @max_state_bytes 32 * 1024
  @max_ui_payload_bytes 256 * 1024
  @max_records_per_widget 256
  @max_record_key_chars 128
  @max_record_value_bytes 16 * 1024
  @uuid_re ~r/^(?:[0-9a-fA-F]{32}|[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})$/
  @widget_client_id_re ~r/^hwg_[A-Za-z0-9_-]{16,36}$/
  @kinds ~w(builtin loop_ui schedule_ui custom_ui)
  @sizes ~w(small medium large)
  @full_width_sizes ~w(medium large)
  @phases ~w(working pinned done archived)
  @placement_owners ~w(user agent)
  @ephemeral_seed_keys ["default:weather", "default:next_holiday", "app:monoid", "app:slack"]

  @doc "Single source of truth for system-managed live-projected onboarding seed keys."
  @spec ephemeral_seed_keys() :: [String.t()]
  def ephemeral_seed_keys, do: @ephemeral_seed_keys

  defmodule Row do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    schema "home_widgets" do
      field(:id, :string, primary_key: true)
      field(:workspace_id, :string)
      field(:space_id, :string)
      field(:kind, :string)
      field(:size, :string)
      field(:sort_order, :integer)
      field(:col, :integer)
      field(:title, :string)
      field(:icon, :string)
      field(:phase, :string)
      field(:placement_owner, :string)
      field(:ui_ref, :string)
      field(:ui_payload, :map)
      field(:view_rev, :integer)
      field(:loop_id, :string)
      field(:schedule_id, :string)
      field(:source_conversation_id, :string)
      field(:source_message_id, :string)
      field(:builtin_type, :string)
      field(:seed_key, :string)
      field(:state_json, :map)
      field(:revision, :integer)
      field(:archived_at, :integer)
      field(:created_at, :integer)
      field(:updated_at, :integer)
    end
  end

  defmodule RecordRow do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    schema "home_widget_records" do
      field(:widget_id, :string, primary_key: true)
      field(:key, :string, primary_key: true)
      field(:workspace_id, :string)
      field(:value, SalixStore.Loops.JsonValue)
      field(:updated_at, :integer)
      field(:by, :string)
    end
  end

  defmodule UIViewRow do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    schema "home_ui_views" do
      field(:workspace_id, :string, primary_key: true)
      field(:ui_ref, :string, primary_key: true)
      field(:ui_payload, :map)
      field(:created_at, :integer)
    end
  end

  @type widget_record :: %{optional(String.t()) => term()}

  @target_widget_id_marker_re ~r/(?<![A-Za-z0-9_-])target_widget_id["'`]*\s*[:=：]\s*["'`]?(hwg_[A-Za-z0-9_-]{16,36})(?![A-Za-z0-9_-])["'`]?/iu
  @widget_id_re ~r/^hwg_[A-Za-z0-9_-]{16,36}$/

  @spec max_widgets_per_space() :: pos_integer()
  def max_widgets_per_space, do: @max_widgets_per_space

  @doc false
  @spec extract_target_widget_ids_from_content(term()) :: [String.t()]
  def extract_target_widget_ids_from_content(text) when is_binary(text) do
    if String.contains?(text, "hwg_") do
      @target_widget_id_marker_re
      |> Regex.scan(text, capture: :all_but_first)
      |> List.flatten()
      |> Enum.map(&String.trim/1)
      |> Enum.filter(&Regex.match?(@widget_id_re, &1))
      |> Enum.uniq()
    else
      []
    end
  end

  def extract_target_widget_ids_from_content(blocks) when is_list(blocks) do
    blocks
    |> Enum.flat_map(fn
      block when is_binary(block) ->
        extract_target_widget_ids_from_content(block)

      %{} = block ->
        extract_target_widget_ids_from_content(Map.get(block, "text") || Map.get(block, :text))

      _ ->
        []
    end)
    |> Enum.uniq()
  end

  def extract_target_widget_ids_from_content(_), do: []

  @doc """
  Records an immutable, tenant-scoped declarative `DynamicUIView` payload under
  `(workspace_id, ui_ref)` so subsequent `home.widget.pin` / `home.widget.update`
  calls resolve `ui_payload` strictly within the owning workspace with zero
  cross-tenant lookup surface.
  """
  @spec register_ui_view(String.t(), String.t(), map()) :: :ok | {:error, term()}
  def register_ui_view(workspace_id, ui_ref, payload)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(ui_ref) and
             is_map(payload) do
    with {:ok, validated_ref} when is_binary(validated_ref) <- validate_optional_ui_ref(ui_ref),
         {:ok, validated_payload} <- validate_ui_payload_map(payload, home_widget: false) do
      now = now_ms()

      Repo.insert(
        %UIViewRow{
          workspace_id: workspace_id,
          ui_ref: validated_ref,
          ui_payload: validated_payload,
          created_at: now
        },
        on_conflict: :nothing,
        conflict_target: [:workspace_id, :ui_ref]
      )

      :ok
    end
  rescue
    DBConnection.OwnershipError ->
      {:error, :repo_unavailable}

    e ->
      Logger.error("HomeWidgets.register_ui_view failed: #{inspect(e.__struct__)}")
      {:error, :unavailable}
  end

  def register_ui_view(_workspace_id, _ui_ref, _payload), do: {:error, :invalid_arguments}

  @doc """
  Atomically registers `ui_ref` -> `payload` in `home_ui_views` AND pins/fills
  a HomeWidget in a single Postgres transaction, passing `payload` directly in
  memory with zero secondary S3/VFS readback and zero redundant validation when
  `prevalidated: true` is supplied by `SalixAgent.Tools.DynamicUI`.
  """
  @spec register_and_pin_view(String.t(), String.t(), map(), map(), keyword()) ::
          {:ok, widget_record(), map() | nil} | {:error, term()}
  def register_and_pin_view(workspace_id, ui_ref, payload, pin_attrs, opts \\ [])

  def register_and_pin_view(workspace_id, ui_ref, payload, pin_attrs, opts)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(ui_ref) and
             is_map(payload) and is_map(pin_attrs) and is_list(opts) do
    prevalidated? = Keyword.get(opts, :prevalidated, false)

    with {:ok, validated_ref} when is_binary(validated_ref) <- validate_optional_ui_ref(ui_ref),
         {:ok, validated_payload} <- validate_or_trust_payload(payload, prevalidated?) do
      widget_id =
        present_string(attr(pin_attrs, "widget_id")) ||
          present_string(attr(pin_attrs, "target_widget_id"))

      if is_binary(widget_id) do
        register_and_fill_working_placeholder(
          workspace_id,
          validated_ref,
          validated_payload,
          widget_id,
          pin_attrs
        )
      else
        register_and_create_pinned_widget(
          workspace_id,
          validated_ref,
          validated_payload,
          pin_attrs
        )
      end
    end
  rescue
    DBConnection.OwnershipError ->
      {:error, :repo_unavailable}

    e ->
      Logger.error("HomeWidgets.register_and_pin_view failed: #{inspect(e.__struct__)}")
      {:error, :unavailable}
  end

  def register_and_pin_view(_workspace_id, _ui_ref, _payload, _pin_attrs, _opts),
    do: {:error, :invalid_arguments}

  defp validate_or_trust_payload(payload, true) when is_map(payload) do
    cond do
      Map.has_key?(payload, "html") or Map.has_key?(payload, :html) or
        Map.has_key?(payload, "script") or Map.has_key?(payload, :script) ->
        {:error, {:invalid_field, "ui_payload", "html/script markup is not permitted"}}

      SalixStore.IntelligentUI.Compiler.cir_payload?(payload) ->
        {:ok, SalixStore.IntelligentUI.MediaCAS.stabilize_cir_media(payload)}

      not is_map(Map.get(payload, "view")) ->
        {:error, {:invalid_field, "ui_payload.view", "pin requires a declarative view or CIR v1"}}

      true ->
        {:ok, payload}
    end
  end

  defp validate_or_trust_payload(payload, _prevalidated?), do: validate_ui_payload_map(payload)

  defp register_and_fill_working_placeholder(
         workspace_id,
         ui_ref,
         ui_payload,
         widget_id,
         pin_attrs
       ) do
    with {:ok, explicit_title} <-
           if(is_nil(attr(pin_attrs, "title")),
             do: {:ok, nil},
             else: validate_title(attr(pin_attrs, "title"))
           ),
         {:ok, icon} <- validate_optional_icon(attr(pin_attrs, "icon")),
         {:ok, loop_id} <- validate_optional_id(attr(pin_attrs, "loop_id"), "loop_id"),
         {:ok, schedule_id} <- validate_optional_id(attr(pin_attrs, "schedule_id"), "schedule_id"),
         {:ok, source_conversation_id} <-
           validate_optional_id(
             attr(pin_attrs, "source_conversation_id"),
             "source_conversation_id"
           ),
         {:ok, source_message_id} <-
           validate_optional_source_message_id(attr(pin_attrs, "source_message_id")),
         {:ok, content_origin} <-
           validate_optional_content_origin(attr(pin_attrs, "content_origin")),
         {:ok, extra_state} <-
           if(is_nil(attr(pin_attrs, "state_json")),
             do: {:ok, nil},
             else: validate_state_json(attr(pin_attrs, "state_json"))
           ),
         {:ok, base_view_rev} <-
           validate_expected_revision(attr(pin_attrs, "base_view_rev")),
         {:ok, expected_revision} <-
           validate_expected_revision(attr(pin_attrs, "expected_revision")) do
      now = now_ms()
      target_phase = if attr(pin_attrs, "phase") == "done", do: "done", else: "pinned"

      result =
        Repo.transaction(fn ->
          insert_ui_view_row!(workspace_id, ui_ref, ui_payload, now)
          HomeSpaces.lock_workspace!(workspace_id, now)

          existing =
            Repo.one(
              from(w in Row,
                where:
                  w.workspace_id == ^workspace_id and w.id == ^widget_id and
                    is_nil(w.archived_at),
                limit: 1
              )
            )

          cond do
            is_nil(existing) ->
              Repo.rollback(:not_found)

            existing.phase == target_phase and existing.ui_ref == ui_ref ->
              {:idempotent, existing}

            existing.phase not in ["working", "pinned"] or existing.kind == "builtin" ->
              Repo.rollback(:not_found)

            is_integer(base_view_rev) and (existing.view_rev || 1) != base_view_rev ->
              Repo.rollback({:conflict, to_map(existing)})

            is_integer(expected_revision) and existing.revision != expected_revision ->
              Repo.rollback({:conflict, to_map(existing)})

            true ->
              next_title =
                cond do
                  is_binary(explicit_title) and explicit_title != "" ->
                    explicit_title

                  SalixStore.IntelligentUI.Compiler.cir_payload?(ui_payload) ->
                    SalixStore.IntelligentUI.Compiler.extract_title(ui_payload) || existing.title

                  is_map(ui_payload["view"]) ->
                    DynamicUIView.extract_title(ui_payload["view"]) || existing.title

                  is_binary(ui_payload["summary"]) and String.trim(ui_payload["summary"]) != "" ->
                    String.slice(String.trim(ui_payload["summary"]), 0, 80)

                  true ->
                    existing.title
                end

              rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)
              final_loop_id = if not is_nil(loop_id), do: loop_id, else: existing.loop_id

              final_schedule_id =
                if not is_nil(schedule_id), do: schedule_id, else: existing.schedule_id

              next_kind =
                promote_bound_kind(existing.kind, final_loop_id, final_schedule_id, true)

              resolved_source_conversation_id =
                resolve_loop_conversation_id(
                  workspace_id,
                  final_loop_id,
                  source_conversation_id
                )

              assert_owns? = attr(pin_attrs, "owns_source") == true

              base_state =
                if is_map(extra_state) do
                  case validate_state_json(
                         Map.merge(
                           strip_legacy_owns_source(existing.state_json || %{}),
                           extra_state
                         )
                       ) do
                    {:ok, merged} -> merged
                    {:error, reason} -> Repo.rollback(reason)
                  end
                else
                  strip_legacy_owns_source(existing.state_json || %{})
                end

              next_state_json =
                apply_content_origin_to_state(
                  existing,
                  base_state,
                  content_origin,
                  existing.phase != "working"
                )

              write_source_conv? =
                not is_nil(resolved_source_conversation_id) and
                  (is_nil(existing.source_conversation_id) or not is_nil(loop_id))

              set_fields =
                [
                  phase: target_phase,
                  title: next_title,
                  ui_ref: ui_ref,
                  ui_payload: ui_payload,
                  state_json: next_state_json,
                  revision: rev,
                  updated_at: now
                ] ++
                  if(next_kind != existing.kind, do: [kind: next_kind], else: []) ++
                  if(not is_nil(icon), do: [icon: icon], else: []) ++
                  if(not is_nil(loop_id), do: [loop_id: loop_id], else: []) ++
                  if(not is_nil(schedule_id), do: [schedule_id: schedule_id], else: []) ++
                  if(write_source_conv?,
                    do: [source_conversation_id: resolved_source_conversation_id],
                    else: []
                  ) ++
                  if(existing.phase == "working" and not is_nil(source_message_id),
                    do: [source_message_id: source_message_id],
                    else: []
                  )

              {_count, [updated]} =
                Repo.update_all(
                  from(w in Row,
                    where: w.workspace_id == ^workspace_id and w.id == ^widget_id,
                    select: w
                  ),
                  set: set_fields,
                  inc: [view_rev: 1]
                )

              detach_loop_id =
                if is_binary(existing.loop_id) and existing.loop_id != final_loop_id,
                  do: existing.loop_id,
                  else: nil

              detach_schedule_id =
                if is_binary(existing.schedule_id) and existing.schedule_id != final_schedule_id,
                  do: existing.schedule_id,
                  else: nil

              {attach_res, detach_res} =
                reconcile_sources_in_tx!(
                  workspace_id,
                  widget_id,
                  final_loop_id,
                  final_schedule_id,
                  assert_owns?,
                  now,
                  explicit_loop?: not is_nil(loop_id),
                  explicit_schedule?: not is_nil(schedule_id),
                  loop_changed?: not is_nil(loop_id) and final_loop_id != existing.loop_id,
                  schedule_changed?:
                    not is_nil(schedule_id) and final_schedule_id != existing.schedule_id,
                  detach_loop_id: detach_loop_id,
                  detach_schedule_id: detach_schedule_id
                )

              updated = apply_cleared_sources(updated, attach_res)

              {:updated, updated, attach_res, detach_res}
          end
        end)

      case result do
        {:ok, {:idempotent, row}} ->
          records = list_records_raw(workspace_id, widget_id)

          {:ok,
           row |> to_map() |> Map.put("records", records) |> attach_source_status(workspace_id),
           nil}

        {:ok, {:updated, row, attach_res, detach_res}} ->
          records = list_records_raw(workspace_id, widget_id)

          record =
            row
            |> to_map()
            |> Map.put("records", records)
            |> attach_source_status(workspace_id)
            |> maybe_put("source_resume_error", attach_res.source_resume_error)
            |> maybe_put("source_missing", if(attach_res.source_missing, do: true, else: nil))

          HomeEvents.broadcast(workspace_id, "widget.updated", %{
            "widget" => record,
            "widget_id" => record["id"],
            "space_id" => record["space_id"],
            "revision" => record["revision"]
          })

          dispatch_source_lifecycle_post_commit(attach_res, detach_res)

          {:ok, record, nil}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp register_and_create_pinned_widget(workspace_id, ui_ref, ui_payload, pin_attrs) do
    requested_space_id = present_string(attr(pin_attrs, "space_id"))
    requested_space_name = present_string(attr(pin_attrs, "space_name"))

    with {:ok, validated_space_name} <-
           validate_pin_space_name(requested_space_id, requested_space_name),
         {:ok, size} <- validate_size(attr(pin_attrs, "size") || "small"),
         {:ok, icon} <- validate_optional_icon(attr(pin_attrs, "icon")),
         {:ok, loop_id} <- validate_optional_id(attr(pin_attrs, "loop_id"), "loop_id"),
         {:ok, schedule_id} <- validate_optional_id(attr(pin_attrs, "schedule_id"), "schedule_id"),
         kind <- promote_bound_kind("custom_ui", loop_id, schedule_id, true),
         {:ok, title} <- resolve_title(attr(pin_attrs, "title"), ui_payload, kind, nil),
         {:ok, raw_source_conversation_id} <-
           validate_optional_id(
             attr(pin_attrs, "source_conversation_id"),
             "source_conversation_id"
           ),
         source_conversation_id <-
           resolve_loop_conversation_id(workspace_id, loop_id, raw_source_conversation_id),
         {:ok, source_message_id} <-
           validate_optional_source_message_id(attr(pin_attrs, "source_message_id")) do
      now = now_ms()
      id = new_widget_id()

      result =
        Repo.transaction(fn ->
          insert_ui_view_row!(workspace_id, ui_ref, ui_payload, now)
          HomeSpaces.lock_workspace!(workspace_id, now)

          {space_id, created_space} =
            HomeSpaces.resolve_or_create_in_tx!(
              workspace_id,
              requested_space_id,
              validated_space_name,
              now
            )

          existing_loop_widget =
            if is_binary(loop_id) and loop_id != "" do
              find_active_by_business_key(workspace_id, space_id, kind, nil, loop_id)
            else
              nil
            end

          case existing_loop_widget do
            %Row{} = existing ->
              rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)

              assert_owns? = attr(pin_attrs, "owns_source") == true

              incoming_content_origin =
                case validate_optional_content_origin(attr(pin_attrs, "content_origin")) do
                  {:ok, val} -> val
                  _ -> nil
                end

              next_state =
                apply_content_origin_to_state(
                  existing,
                  strip_legacy_owns_source(existing.state_json || %{}),
                  incoming_content_origin,
                  existing.phase != "working"
                )

              final_schedule_id =
                if not is_nil(schedule_id), do: schedule_id, else: existing.schedule_id

              write_source_conv? =
                not is_nil(source_conversation_id) and
                  (is_nil(existing.source_conversation_id) or not is_nil(loop_id))

              set_fields =
                [
                  kind: kind,
                  title: title,
                  phase: if(existing.phase == "working", do: "pinned", else: existing.phase),
                  ui_ref: ui_ref,
                  ui_payload: ui_payload,
                  state_json: next_state,
                  revision: rev,
                  updated_at: now
                ] ++
                  if(not is_nil(icon), do: [icon: icon], else: []) ++
                  if(not is_nil(schedule_id), do: [schedule_id: schedule_id], else: []) ++
                  if(write_source_conv?,
                    do: [source_conversation_id: source_conversation_id],
                    else: []
                  ) ++
                  if(existing.phase == "working" and not is_nil(source_message_id),
                    do: [source_message_id: source_message_id],
                    else: []
                  )

              {_count, [updated]} =
                Repo.update_all(
                  from(w in Row,
                    where: w.workspace_id == ^workspace_id and w.id == ^existing.id,
                    select: w
                  ),
                  set: set_fields,
                  inc: [view_rev: 1]
                )

              final_loop_id = loop_id || existing.loop_id

              detach_loop_id =
                if is_binary(existing.loop_id) and existing.loop_id != final_loop_id,
                  do: existing.loop_id,
                  else: nil

              detach_schedule_id =
                if is_binary(existing.schedule_id) and existing.schedule_id != final_schedule_id,
                  do: existing.schedule_id,
                  else: nil

              {attach_res, detach_res} =
                reconcile_sources_in_tx!(
                  workspace_id,
                  existing.id,
                  final_loop_id,
                  final_schedule_id,
                  assert_owns?,
                  now,
                  explicit_loop?: not is_nil(loop_id),
                  explicit_schedule?: not is_nil(schedule_id),
                  loop_changed?: not is_nil(loop_id) and final_loop_id != existing.loop_id,
                  schedule_changed?:
                    not is_nil(schedule_id) and final_schedule_id != existing.schedule_id,
                  detach_loop_id: detach_loop_id,
                  detach_schedule_id: detach_schedule_id
                )

              updated = apply_cleared_sources(updated, attach_res)

              {:updated, updated, created_space, attach_res, detach_res, []}

            nil ->
              if is_binary(source_message_id) and source_message_id != "" and
                   count_by_source_message(workspace_id, source_message_id) >=
                     @max_agent_widgets_per_turn do
                Repo.rollback(:per_turn_widget_limit_reached)
              end

              unarchived_rows =
                from(w in Row,
                  where:
                    w.workspace_id == ^workspace_id and w.space_id == ^space_id and
                      is_nil(w.archived_at)
                )
                |> Repo.all()

              active_count = Enum.count(unarchived_rows, &(&1.phase != "archived"))

              if active_count >= @max_widgets_per_space do
                Repo.rollback(:widget_limit_reached)
              end

              rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)

              shifted_rows =
                evacuate_slot_collision_in_tx!(
                  workspace_id,
                  unarchived_rows,
                  space_id,
                  0,
                  0,
                  size,
                  rev,
                  now
                )

              row = %Row{
                id: id,
                workspace_id: workspace_id,
                space_id: space_id,
                kind: kind,
                size: size,
                sort_order: 0,
                col: 0,
                title: title,
                icon: icon,
                phase: "pinned",
                placement_owner: "agent",
                ui_ref: ui_ref,
                ui_payload: ui_payload,
                view_rev: 1,
                loop_id: loop_id,
                schedule_id: schedule_id,
                source_conversation_id: source_conversation_id,
                source_message_id: source_message_id,
                builtin_type: nil,
                state_json: %{},
                revision: rev,
                archived_at: nil,
                created_at: now,
                updated_at: now
              }

              inserted = Repo.insert!(row)

              attach_res =
                attach_sources_in_tx!(
                  workspace_id,
                  id,
                  loop_id,
                  schedule_id,
                  attr(pin_attrs, "owns_source") == true,
                  now
                )

              {:created, inserted, created_space, attach_res, nil, shifted_rows}
          end
        end)

      case result do
        {:ok, {outcome, row, created_space, attach_res, detach_res, shifted_rows}} ->
          records = list_records_raw(workspace_id, row.id)

          record =
            row
            |> to_map()
            |> Map.put("records", records)
            |> attach_source_status(workspace_id)
            |> maybe_put("source_resume_error", attach_res && attach_res.source_resume_error)
            |> maybe_put(
              "source_missing",
              if(attach_res && attach_res.source_missing, do: true, else: nil)
            )

          if is_map(created_space) do
            HomeEvents.broadcast(workspace_id, "space.created", %{
              "space" => created_space,
              "space_id" => created_space["id"],
              "revision" => created_space["revision"]
            })
          end

          if shifted_rows != [] do
            HomeEvents.broadcast(workspace_id, "widgets.reordered", %{
              "widgets" => rows_to_maps(workspace_id, shifted_rows),
              "revision" => row.revision
            })
          end

          event_type = if outcome == :updated, do: "widget.updated", else: "widget.created"

          HomeEvents.broadcast(workspace_id, event_type, %{
            "widget" => record,
            "widget_id" => record["id"],
            "space_id" => record["space_id"],
            "revision" => record["revision"]
          })

          dispatch_source_lifecycle_post_commit(attach_res, detach_res)

          {:ok, record, created_space}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp insert_ui_view_row!(workspace_id, ui_ref, ui_payload, now) do
    Repo.insert!(
      %UIViewRow{
        workspace_id: workspace_id,
        ui_ref: ui_ref,
        ui_payload: ui_payload,
        created_at: now
      },
      on_conflict: :nothing,
      conflict_target: [:workspace_id, :ui_ref]
    )
  end

  defp validate_pin_space_name(nil, space_name) when is_binary(space_name),
    do: HomeSpaces.validate_space_name(space_name)

  defp validate_pin_space_name(_space_id, _space_name), do: {:ok, nil}

  defp has_declarative_ui?(ui_ref, ui_payload) do
    (is_binary(ui_ref) and String.trim(ui_ref) != "") or is_map(ui_payload)
  end

  defp promote_bound_kind("builtin", _loop_id, _schedule_id, _has_ui?), do: "builtin"
  defp promote_bound_kind(_kind, _loop_id, _schedule_id, true), do: "custom_ui"

  defp promote_bound_kind("custom_ui", loop_id, schedule_id, false) do
    cond do
      is_binary(schedule_id) and schedule_id != "" -> "schedule_ui"
      is_binary(loop_id) and loop_id != "" -> "loop_ui"
      true -> "custom_ui"
    end
  end

  defp promote_bound_kind(kind, _loop_id, _schedule_id, false), do: kind

  defp resolve_loop_conversation_id(workspace_id, loop_id, fallback_conversation_id)
       when is_binary(workspace_id) and workspace_id != "" and is_binary(loop_id) and
              loop_id != "" do
    case SalixStore.Loops.get_group_owned(loop_id, workspace_id) do
      {:ok, %{"task_conversation_id" => task_conv_id}}
      when is_binary(task_conv_id) and task_conv_id != "" ->
        task_conv_id

      _ ->
        fallback_conversation_id
    end
  end

  defp resolve_loop_conversation_id(_workspace_id, _loop_id, fallback_conversation_id),
    do: fallback_conversation_id

  defp maybe_backfill_loop_id(workspace_id, kind, nil, source_conversation_id)
       when kind in ["loop_ui", "schedule_ui"] and is_binary(workspace_id) and
              workspace_id != "" and is_binary(source_conversation_id) and
              source_conversation_id != "" do
    case SalixStore.Loops.find_by_task_conversation(workspace_id, source_conversation_id) do
      {:ok, %{"id" => loop_id}} when is_binary(loop_id) and loop_id != "" -> loop_id
      _ -> nil
    end
  end

  defp maybe_backfill_loop_id(_workspace_id, _kind, loop_id, _source_conversation_id), do: loop_id

  @doc "Looks up a registered `ui_payload` strictly within `workspace_id`."
  @spec get_ui_view(String.t(), String.t()) :: {:ok, map()} | :not_found
  def get_ui_view(workspace_id, ui_ref)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(ui_ref) and ui_ref != "" do
    case Repo.one(
           from(v in UIViewRow,
             where: v.workspace_id == ^workspace_id and v.ui_ref == ^ui_ref,
             select: v.ui_payload,
             limit: 1
           )
         ) do
      %{} = payload ->
        case validate_ui_payload_map(payload) do
          {:ok, valid} -> {:ok, valid}
          {:error, _} -> :not_found
        end

      _ ->
        :not_found
    end
  rescue
    _ -> :not_found
  end

  def get_ui_view(_workspace_id, _ui_ref), do: :not_found

  @doc """
  Returns the full active Home layout for `workspace_id` in 2 indexed SQL queries
  (1: active HomeSpaces + monotonic workspace revision + dismissed builtin types;
   2: active HomeWidgets + their persistent Records via LATERAL index lookup), zero N+1.
  """
  @spec get_layout(String.t()) :: {:ok, map()} | {:error, term()}
  def get_layout(workspace_id) when is_binary(workspace_id) and workspace_id != "" do
    {spaces, workspace_rev, defaults_seeded_at, dismissed_raw, dismissed_loop_raw} =
      fetch_spaces_and_meta(workspace_id)

    {spaces, workspace_rev, defaults_seeded_at, dismissed_raw, dismissed_loop_raw} =
      if spaces == [] do
        :ok = HomeSpaces.ensure_default_space(workspace_id)
        fetch_spaces_and_meta(workspace_id)
      else
        {spaces, workspace_rev, defaults_seeded_at, dismissed_raw, dismissed_loop_raw}
      end

    active_space_ids = MapSet.new(spaces, & &1["id"])

    widgets =
      fetch_widgets_with_records(workspace_id)
      |> Enum.filter(&MapSet.member?(active_space_ids, &1["space_id"]))

    active_builtin_types =
      widgets
      |> Enum.filter(&(&1["phase"] != "archived"))
      |> Enum.map(& &1["builtin_type"])
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    dismissed_builtin_types =
      Enum.reject(dismissed_raw, &MapSet.member?(active_builtin_types, &1))

    active_loop_conv_ids =
      widgets
      |> Enum.filter(fn w ->
        w["phase"] != "archived" and
          ((is_binary(w["loop_id"]) and w["loop_id"] != "") or
             (is_binary(w["schedule_id"]) and w["schedule_id"] != "") or
             w["kind"] in ["loop_ui", "schedule_ui"]) and
          is_binary(w["source_conversation_id"]) and w["source_conversation_id"] != ""
      end)
      |> Enum.map(& &1["source_conversation_id"])
      |> MapSet.new()

    dismissed_loop_conversation_ids =
      Enum.reject(dismissed_loop_raw, &MapSet.member?(active_loop_conv_ids, &1))

    dismissed_seed_keys =
      case Enum.find(spaces, &(&1["is_default"] == true)) || List.first(spaces) do
        %{"dismissed_seed_keys" => keys} when is_list(keys) -> keys
        _ -> []
      end

    {:ok,
     %{
       "workspace_id" => workspace_id,
       "revision" => workspace_rev,
       "defaults_seeded_at" => defaults_seeded_at,
       "spaces" => spaces,
       "widgets" => widgets,
       "dismissed_builtin_types" => dismissed_builtin_types,
       "dismissed_seed_keys" => dismissed_seed_keys,
       "dismissed_loop_conversation_ids" => dismissed_loop_conversation_ids
     }}
  rescue
    e ->
      Logger.error("HomeWidgets.get_layout failed: #{inspect(e.__struct__)}")
      {:error, :unavailable}
  end

  def get_layout(_workspace_id), do: {:error, :invalid_workspace_id}

  defp fetch_spaces_and_meta(workspace_id) do
    %{
      rows: [
        [spaces_json, workspace_rev, defaults_seeded_at, dismissed_json, dismissed_loops_json]
      ]
    } =
      Repo.query!(
        """
        SELECT
          COALESCE(
            (
              SELECT jsonb_agg(to_jsonb(s) ORDER BY s.sort_order ASC, s.created_at ASC)
              FROM (
                SELECT
                  id, workspace_id, name, icon, theme, sort_order,
                  is_default, dismissed_seed_keys, revision, created_at, updated_at
                FROM home_spaces
                WHERE workspace_id = $1 AND archived_at IS NULL
                ORDER BY sort_order ASC, created_at ASC
                LIMIT $2
              ) s
            ),
            '[]'::jsonb
          ) AS spaces,
          COALESCE(
            (SELECT revision FROM home_workspace_revisions WHERE workspace_id = $1),
            0
          ) AS workspace_revision,
          (SELECT defaults_seeded_at FROM home_workspace_revisions WHERE workspace_id = $1) AS defaults_seeded_at,
          COALESCE(
            (
              SELECT jsonb_agg(b.builtin_type)
              FROM (
                SELECT DISTINCT builtin_type
                FROM home_widgets
                WHERE workspace_id = $1
                  AND kind = 'builtin'
                  AND archived_at IS NOT NULL
                  AND builtin_type IS NOT NULL
                LIMIT 64
              ) b
            ),
            '[]'::jsonb
          ) AS dismissed_builtin_types,
          COALESCE(
            (
              SELECT jsonb_agg(dl.conv_id)
              FROM (
                SELECT
                  COALESCE(l.task_conversation_id, w.source_conversation_id) AS conv_id,
                  MAX(COALESCE(w.archived_at, w.updated_at)) AS latest_ts
                FROM home_widgets w
                LEFT JOIN agent_loops l
                  ON l.group_id = w.workspace_id AND l.id = w.loop_id
                WHERE w.workspace_id = $1
                  AND (w.archived_at IS NOT NULL OR w.phase = 'archived')
                  AND (w.loop_id IS NOT NULL OR w.schedule_id IS NOT NULL OR w.kind IN ('loop_ui', 'schedule_ui'))
                  AND COALESCE(l.task_conversation_id, w.source_conversation_id) IS NOT NULL
                  AND COALESCE(l.task_conversation_id, w.source_conversation_id) <> ''
                GROUP BY COALESCE(l.task_conversation_id, w.source_conversation_id)
                ORDER BY latest_ts DESC, conv_id ASC
                LIMIT 256
              ) dl
            ),
            '[]'::jsonb
          ) AS dismissed_loop_conversation_ids
        """,
        [workspace_id, HomeSpaces.max_spaces_per_workspace()]
      )

    spaces =
      (spaces_json || [])
      |> Enum.map(fn space ->
        Map.update(
          space,
          "theme",
          HomeSpaces.default_theme(),
          &HomeSpaces.normalize_stored_theme/1
        )
      end)

    {spaces, workspace_rev || 0, defaults_seeded_at, dismissed_json || [],
     dismissed_loops_json || []}
  end

  defp fetch_widgets_with_records(workspace_id) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT
          w.id,
          w.workspace_id,
          w.space_id,
          w.kind,
          w.size,
          w.sort_order,
          w.col,
          w.title,
          w.icon,
          w.phase,
          w.placement_owner,
          w.ui_ref,
          w.ui_payload,
          w.view_rev,
          w.loop_id,
          l.task_conversation_id AS source_loop_task_id,
          w.schedule_id,
          COALESCE(l.task_conversation_id, w.source_conversation_id) AS source_conversation_id,
          w.source_message_id,
          w.builtin_type,
          w.seed_key,
          w.state_json,
          w.revision,
          w.created_at,
          w.updated_at,
          COALESCE(l.status, sc.status) AS source_status,
          COALESCE(r.records, '[]'::jsonb) AS records
        FROM (
          SELECT
            id, workspace_id, space_id, kind, size, sort_order, col, title, icon,
            phase, placement_owner, ui_ref, ui_payload, view_rev, loop_id,
            schedule_id, source_conversation_id, source_message_id, builtin_type,
            seed_key, state_json, revision, created_at, updated_at
          FROM home_widgets
          WHERE workspace_id = $1 AND archived_at IS NULL
          ORDER BY sort_order ASC, col ASC, created_at ASC
          LIMIT $2
        ) w
        LEFT JOIN agent_loops l
          ON l.group_id = w.workspace_id AND l.id = w.loop_id
        LEFT JOIN schedules sc
          ON sc.id = w.schedule_id
          AND (
            (sc.receiver = 'task' AND sc.payload ->> 'agent_group_id' = w.workspace_id)
            OR (
              sc.receiver <> 'task'
              AND EXISTS (
                SELECT 1 FROM salix_agents a
                WHERE a.agent_id = sc.agent_id AND a.group_id = w.workspace_id
              )
            )
          )
        LEFT JOIN LATERAL (
          SELECT jsonb_agg(
            jsonb_build_object(
              'widget_id', rec.widget_id,
              'key', rec.key,
              'value', rec.value,
              'updated_at', rec.updated_at,
              'by', rec.by
            )
            ORDER BY rec.key ASC
          ) AS records
          FROM (
            SELECT widget_id, key, value, updated_at, by
            FROM home_widget_records
            WHERE workspace_id = $1 AND widget_id = w.id
            ORDER BY key ASC
            LIMIT $3
          ) rec
        ) r ON true
        ORDER BY w.sort_order ASC, w.col ASC, w.created_at ASC
        """,
        [workspace_id, @max_widgets_per_workspace, @max_records_per_widget]
      )

    Enum.map(rows, fn [
                        id,
                        ws_id,
                        space_id,
                        kind,
                        size,
                        sort_order,
                        col,
                        title,
                        icon,
                        phase,
                        placement_owner,
                        ui_ref,
                        ui_payload,
                        view_rev,
                        loop_id,
                        source_loop_task_id,
                        schedule_id,
                        source_conversation_id,
                        source_message_id,
                        builtin_type,
                        seed_key,
                        state_json,
                        revision,
                        created_at,
                        updated_at,
                        source_status,
                        records
                      ] ->
      normalized_kind =
        if kind != "builtin" and has_declarative_ui?(ui_ref, ui_payload),
          do: "custom_ui",
          else: kind

      %{
        "id" => id,
        "workspace_id" => ws_id,
        "space_id" => space_id,
        "kind" => normalized_kind,
        "size" => normalize_size(size),
        "sort_order" => sort_order,
        "col" => col || 0,
        "title" => title,
        "icon" => icon,
        "phase" => phase || "pinned",
        "placement_owner" => placement_owner || "user",
        "ui_ref" => ui_ref,
        "ui_payload" => SalixStore.IntelligentUI.MediaCAS.resign_cir_media(ui_payload),
        "view_rev" => view_rev || 1,
        "loop_id" => loop_id,
        "source_loop_task_id" => source_loop_task_id,
        "schedule_id" => schedule_id,
        "source_status" => source_status,
        "source_conversation_id" => source_conversation_id,
        "source_message_id" => source_message_id,
        "builtin_type" => builtin_type,
        "seed_key" => seed_key,
        "state_json" => strip_legacy_owns_source(state_json || %{}),
        "records" => records || [],
        "revision" => revision,
        "created_at" => created_at,
        "updated_at" => updated_at
      }
    end)
  end

  @doc "Lists active Widgets for `workspace_id`, optionally filtered by `space_id`."
  @spec list(String.t(), keyword()) :: {:ok, [widget_record()]} | {:error, term()}
  def list(workspace_id, opts \\ [])

  def list(workspace_id, opts) when is_binary(workspace_id) and workspace_id != "" do
    space_id = Keyword.get(opts, :space_id)
    include_archived_phase = Keyword.get(opts, :include_archived_phase, false)

    base =
      if is_binary(space_id) and space_id != "" do
        from(w in Row,
          where:
            w.workspace_id == ^workspace_id and w.space_id == ^space_id and is_nil(w.archived_at),
          order_by: [asc: w.sort_order, asc: w.col, asc: w.created_at],
          limit: @max_widgets_per_space
        )
      else
        from(w in Row,
          where: w.workspace_id == ^workspace_id and is_nil(w.archived_at),
          order_by: [asc: w.sort_order, asc: w.col, asc: w.created_at],
          limit: @max_widgets_per_workspace
        )
      end

    query =
      if include_archived_phase,
        do: base,
        else: from(w in base, where: w.phase != "archived")

    rows = Repo.all(query)
    {:ok, rows_to_maps(workspace_id, rows) |> attach_source_statuses(workspace_id)}
  rescue
    _ -> {:error, :unavailable}
  end

  def list(_workspace_id, _opts), do: {:error, :invalid_workspace_id}

  @doc "Fetches one active Widget scoped to `workspace_id`, including its persistent records."
  @spec get(String.t(), String.t()) :: {:ok, widget_record()} | {:error, term()}
  def get(workspace_id, widget_id)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(widget_id) and
             widget_id != "" do
    query =
      from(w in Row,
        where: w.workspace_id == ^workspace_id and w.id == ^widget_id and is_nil(w.archived_at),
        limit: 1
      )

    case Repo.one(query) do
      nil ->
        {:error, :not_found}

      row ->
        records = list_records_raw(workspace_id, widget_id)

        {:ok,
         row |> to_map() |> Map.put("records", records) |> attach_source_status(workspace_id)}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def get(_workspace_id, _widget_id), do: {:error, :not_found}

  @doc """
  Counts active widgets created from a specific `source_message_id` in `workspace_id`
  (used to enforce the per-turn agent creation cap of 3 widgets).
  """
  @spec count_by_source_message(String.t(), String.t()) :: non_neg_integer()
  def count_by_source_message(workspace_id, source_message_id)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(source_message_id) and
             source_message_id != "" do
    from(w in Row,
      where:
        w.workspace_id == ^workspace_id and w.source_message_id == ^source_message_id and
          is_nil(w.archived_at),
      select: count(w.id)
    )
    |> Repo.one()
    |> Kernel.||(0)
  rescue
    _ -> 0
  end

  def count_by_source_message(_workspace_id, _source_message_id), do: 0

  @doc """
  Creates/pins a new Widget into a HomeSpace (defaults to the workspace's default
  HomeSpace when `space_id` is omitted). Resolves `ui_payload` from immutable
  `SalixStore.Blob` when `ui_ref` is provided without an explicit payload.
  """
  @spec create(String.t(), map()) :: {:ok, widget_record()} | {:error, term()}
  def create(workspace_id, attrs)
      when is_binary(workspace_id) and workspace_id != "" and is_map(attrs) do
    with {:ok, client_id} <- validate_optional_client_id(attr(attrs, "id")),
         {:ok, space_id} <- resolve_target_space(workspace_id, attr(attrs, "space_id")),
         {:ok, phase} <- validate_phase(attr(attrs, "phase") || "pinned"),
         {:ok, raw_kind} <-
           validate_kind(
             attr(attrs, "kind") || if(phase == "working", do: "custom_ui", else: nil)
           ),
         {:ok, size} <- validate_size(attr(attrs, "size") || "small"),
         {:ok, explicit_col} <- validate_optional_col(attr(attrs, "col")),
         {:ok, explicit_sort_order} <- validate_optional_sort_order(attr(attrs, "sort_order")),
         {:ok, placement_owner} <-
           validate_placement_owner(attr(attrs, "placement_owner") || "user"),
         {:ok, icon} <- validate_optional_icon(attr(attrs, "icon")),
         {:ok, ui_ref} <- validate_optional_ui_ref(attr(attrs, "ui_ref")),
         {:ok, state_json} <- validate_state_json(attr(attrs, "state_json") || %{}),
         {:ok, ui_payload} <-
           resolve_ui_payload(workspace_id, ui_ref, attr(attrs, "ui_payload"),
             require_known_ui_ref: placement_owner == "agent"
           ),
         ui_payload = maybe_backfill_ui_payload_from_state(phase, ui_payload, state_json),
         {:ok, raw_source_conversation_id} <-
           validate_optional_id(attr(attrs, "source_conversation_id"), "source_conversation_id"),
         {:ok, raw_loop_id} <- validate_optional_id(attr(attrs, "loop_id"), "loop_id"),
         loop_id =
           maybe_backfill_loop_id(workspace_id, raw_kind, raw_loop_id, raw_source_conversation_id),
         source_conversation_id =
           resolve_loop_conversation_id(workspace_id, loop_id, raw_source_conversation_id),
         {:ok, schedule_id} <- validate_optional_id(attr(attrs, "schedule_id"), "schedule_id"),
         kind =
           promote_bound_kind(
             raw_kind,
             loop_id,
             schedule_id,
             has_declarative_ui?(ui_ref, ui_payload)
           ),
         {:ok, title} <-
           resolve_title(attr(attrs, "title"), ui_payload, kind, attr(attrs, "builtin_type")),
         {:ok, source_message_id} <-
           validate_optional_source_message_id(attr(attrs, "source_message_id")),
         {:ok, builtin_type} <- validate_optional_id(attr(attrs, "builtin_type"), "builtin_type") do
      now = now_ms()
      id = client_id || new_widget_id()
      col = explicit_col || 0

      result =
        Repo.transaction(fn ->
          HomeSpaces.lock_workspace!(workspace_id, now)
          existing_row = if client_id, do: Repo.get(Row, client_id), else: nil

          business_existing =
            if is_nil(existing_row) do
              find_active_by_business_key(workspace_id, space_id, kind, builtin_type, loop_id)
            else
              nil
            end

          cond do
            existing_row && existing_row.workspace_id != workspace_id ->
              Repo.rollback(:conflict)

            existing_row && is_nil(existing_row.archived_at) ->
              {:existing, existing_row}

            business_existing ->
              upsert_existing_business_widget_in_tx!(
                workspace_id,
                business_existing,
                %{
                  kind: kind,
                  title: title,
                  icon: icon,
                  phase: phase,
                  ui_ref: ui_ref,
                  ui_payload: ui_payload,
                  schedule_id: schedule_id,
                  source_conversation_id: source_conversation_id,
                  assert_owns?: attr(attrs, "owns_source") == true
                },
                now
              )

            existing_row ->
              unless space_active?(workspace_id, space_id) do
                Repo.rollback(:space_not_found)
              end

              other_unarchived_rows =
                from(w in Row,
                  where:
                    w.workspace_id == ^workspace_id and w.space_id == ^space_id and
                      w.id != ^client_id and is_nil(w.archived_at)
                )
                |> Repo.all()

              active_count = Enum.count(other_unarchived_rows, &(&1.phase != "archived"))

              if active_count >= @max_widgets_per_space do
                Repo.rollback(:widget_limit_reached)
              end

              sort_order =
                if is_integer(explicit_sort_order),
                  do: explicit_sort_order,
                  else: existing_row.sort_order

              target_col =
                if is_integer(explicit_col),
                  do: explicit_col,
                  else: existing_row.col || 0

              ephemeral_unedited? =
                system_refreshed_slack?(existing_row) or
                  (existing_row.seed_key in @ephemeral_seed_keys and
                     ((existing_row.view_rev || 1) <= 1 or
                        existing_row.state_json["_ephemeral_view_rev"] == existing_row.view_rev) and
                     is_nil(existing_row.ui_ref))

              # Put back, it has what was done in it, and what is said of it now.
              # For untouched ephemeral preset cards, never persist client-echoed
              # viewer-projected ui_payload / state_json / synthetic ui_ref back into
              # the shared DB row.
              state_json =
                if ephemeral_unedited? do
                  existing_row.state_json || %{}
                else
                  case validate_state_json(Map.merge(existing_row.state_json || %{}, state_json)) do
                    {:ok, merged} -> merged
                    {:error, reason} -> Repo.rollback(reason)
                  end
                end

              rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)

              shifted_rows =
                evacuate_slot_collision_in_tx!(
                  workspace_id,
                  other_unarchived_rows,
                  space_id,
                  sort_order,
                  target_col,
                  size,
                  rev,
                  now
                )

              restored_ui_payload =
                cond do
                  ephemeral_unedited? -> existing_row.ui_payload
                  not is_nil(ui_payload) -> ui_payload
                  ui_ref == existing_row.ui_ref -> existing_row.ui_payload
                  true -> nil
                end

              restored_ui_ref =
                if ephemeral_unedited?,
                  do: existing_row.ui_ref,
                  else: ui_ref || existing_row.ui_ref

              restored_loop_id = loop_id || existing_row.loop_id
              restored_schedule_id = schedule_id || existing_row.schedule_id

              restored_kind =
                promote_bound_kind(
                  kind,
                  restored_loop_id,
                  restored_schedule_id,
                  has_declarative_ui?(restored_ui_ref, restored_ui_payload)
                )

              {_count, [restored]} =
                Repo.update_all(
                  from(w in Row,
                    where: w.workspace_id == ^workspace_id and w.id == ^client_id,
                    select: w
                  ),
                  set: [
                    space_id: space_id,
                    kind: restored_kind,
                    size: size,
                    sort_order: sort_order,
                    col: target_col,
                    title: title,
                    icon: icon,
                    phase: phase,
                    ui_ref: restored_ui_ref,
                    ui_payload: restored_ui_payload,
                    loop_id: restored_loop_id,
                    schedule_id: restored_schedule_id,
                    source_conversation_id:
                      source_conversation_id || existing_row.source_conversation_id,
                    state_json: state_json,
                    archived_at: nil,
                    revision: rev,
                    updated_at: now
                  ]
                )

              # Undo/unarchive of a seeded widget clears its dismissed_seed_keys
              # tombstone so future reconnect/re-onboarding still works cleanly.
              if is_binary(existing_row.seed_key) and existing_row.seed_key != "" do
                Repo.query!(
                  """
                  UPDATE home_spaces
                  SET dismissed_seed_keys = array_remove(dismissed_seed_keys, $1),
                      updated_at = $2
                  WHERE workspace_id = $3
                    AND is_default = true
                  """,
                  [existing_row.seed_key, now, workspace_id]
                )
              end

              assert_owns? = attr(attrs, "owns_source") == true

              attach_res =
                attach_sources_in_tx!(
                  workspace_id,
                  client_id,
                  restored_loop_id,
                  restored_schedule_id,
                  assert_owns?,
                  now,
                  explicit_loop?: not is_nil(loop_id) and loop_id != existing_row.loop_id,
                  explicit_schedule?:
                    not is_nil(schedule_id) and schedule_id != existing_row.schedule_id
                )

              restored = apply_cleared_sources(restored, attach_res)

              {:created, restored, shifted_rows, attach_res}

            true ->
              unless space_active?(workspace_id, space_id) do
                Repo.rollback(:space_not_found)
              end

              if placement_owner == "agent" and is_binary(source_message_id) and
                   source_message_id != "" and
                   count_by_source_message(workspace_id, source_message_id) >=
                     @max_agent_widgets_per_turn do
                Repo.rollback(:per_turn_widget_limit_reached)
              end

              unarchived_rows =
                from(w in Row,
                  where:
                    w.workspace_id == ^workspace_id and w.space_id == ^space_id and
                      is_nil(w.archived_at)
                )
                |> Repo.all()

              active_count = Enum.count(unarchived_rows, &(&1.phase != "archived"))

              if active_count >= @max_widgets_per_space do
                Repo.rollback(:widget_limit_reached)
              end

              sort_order =
                if is_integer(explicit_sort_order),
                  do: explicit_sort_order,
                  else: 0

              rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)

              shifted_rows =
                evacuate_slot_collision_in_tx!(
                  workspace_id,
                  unarchived_rows,
                  space_id,
                  sort_order,
                  col,
                  size,
                  rev,
                  now
                )

              row = %Row{
                id: id,
                workspace_id: workspace_id,
                space_id: space_id,
                kind: kind,
                size: size,
                sort_order: sort_order,
                col: col,
                title: title,
                icon: icon,
                phase: phase,
                placement_owner: placement_owner,
                ui_ref: ui_ref,
                ui_payload: ui_payload,
                view_rev: 1,
                loop_id: loop_id,
                schedule_id: schedule_id,
                source_conversation_id: source_conversation_id,
                source_message_id: source_message_id,
                builtin_type: builtin_type,
                state_json: state_json,
                revision: rev,
                archived_at: nil,
                created_at: now,
                updated_at: now
              }

              inserted = Repo.insert!(row)

              assert_owns? = attr(attrs, "owns_source") == true

              attach_res =
                attach_sources_in_tx!(
                  workspace_id,
                  id,
                  loop_id,
                  schedule_id,
                  assert_owns?,
                  now
                )

              {:created, inserted, shifted_rows, attach_res}
          end
        end)

      case result do
        {:ok, {:existing, row}} ->
          records = list_records_raw(workspace_id, row.id)

          {:ok,
           row |> to_map() |> Map.put("records", records) |> attach_source_status(workspace_id)}

        {:ok, {:updated, row, attach_res, detach_res}} ->
          records = list_records_raw(workspace_id, row.id)

          record =
            row
            |> to_map()
            |> Map.put("records", records)
            |> attach_source_status(workspace_id)
            |> maybe_put("source_resume_error", attach_res && attach_res.source_resume_error)
            |> maybe_put(
              "source_missing",
              if(attach_res && attach_res.source_missing, do: true, else: nil)
            )

          HomeEvents.broadcast(workspace_id, "widget.updated", %{
            "widget" => record,
            "widget_id" => record["id"],
            "space_id" => record["space_id"],
            "revision" => record["revision"]
          })

          dispatch_source_lifecycle_post_commit(attach_res, detach_res)

          {:ok, record}

        {:ok, {:created, row, shifted_rows, attach_res}} ->
          if shifted_rows != [] do
            HomeEvents.broadcast(workspace_id, "widgets.reordered", %{
              "widgets" => rows_to_maps(workspace_id, shifted_rows),
              "revision" => row.revision
            })
          end

          records = list_records_raw(workspace_id, row.id)

          record =
            row
            |> to_map()
            |> Map.put("records", records)
            |> attach_source_status(workspace_id)
            |> maybe_put("source_resume_error", attach_res && attach_res.source_resume_error)
            |> maybe_put(
              "source_missing",
              if(attach_res && attach_res.source_missing, do: true, else: nil)
            )

          HomeEvents.broadcast(workspace_id, "widget.created", %{
            "widget" => record,
            "widget_id" => record["id"],
            "space_id" => record["space_id"],
            "revision" => record["revision"]
          })

          dispatch_source_lifecycle_post_commit(attach_res, nil)

          {:ok, record}

        {:error, reason} ->
          {:error, reason}
      end
    end
  rescue
    e ->
      log_create_error(e)
      {:error, :unavailable}
  end

  def create(_workspace_id, _attrs), do: {:error, :invalid_arguments}

  @doc """
  Atomically fills a `phase: "working"` placeholder widget in place with `ui_ref`,
  `ui_payload`, `title`, and transitions `phase` to `"pinned"` (or `"done"` when
  explicitly requested) while preserving the placeholder's locked `space_id`, `size`,
  `col`, and `sort_order`. Broadcasts SSE `widget.updated`.
  """
  @spec pin_working_placeholder(String.t(), String.t(), map()) ::
          {:ok, widget_record()} | {:error, term()}
  def pin_working_placeholder(workspace_id, widget_id, attrs)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(widget_id) and
             widget_id != "" and is_map(attrs) do
    require_known? = attr(attrs, "require_known_ui_ref") == true

    with {:ok, ui_ref} <- validate_optional_ui_ref(attr(attrs, "ui_ref")),
         {:ok, ui_payload} <-
           resolve_ui_payload(workspace_id, ui_ref, attr(attrs, "ui_payload"),
             require_known_ui_ref: require_known?
           ),
         {:ok, explicit_title} <-
           if(is_nil(attr(attrs, "title")),
             do: {:ok, nil},
             else: validate_title(attr(attrs, "title"))
           ),
         {:ok, icon} <- validate_optional_icon(attr(attrs, "icon")),
         {:ok, loop_id} <- validate_optional_id(attr(attrs, "loop_id"), "loop_id"),
         {:ok, schedule_id} <- validate_optional_id(attr(attrs, "schedule_id"), "schedule_id"),
         {:ok, source_conversation_id} <-
           validate_optional_id(attr(attrs, "source_conversation_id"), "source_conversation_id"),
         {:ok, source_message_id} <-
           validate_optional_source_message_id(attr(attrs, "source_message_id")),
         {:ok, content_origin} <-
           validate_optional_content_origin(attr(attrs, "content_origin")),
         {:ok, extra_state} <-
           if(is_nil(attr(attrs, "state_json")),
             do: {:ok, nil},
             else: validate_state_json(attr(attrs, "state_json"))
           ),
         {:ok, base_view_rev} <-
           validate_expected_revision(attr(attrs, "base_view_rev")),
         {:ok, expected_revision} <-
           validate_expected_revision(attr(attrs, "expected_revision")) do
      now = now_ms()
      target_phase = if attr(attrs, "phase") == "done", do: "done", else: "pinned"

      result =
        Repo.transaction(fn ->
          HomeSpaces.lock_workspace!(workspace_id, now)

          existing =
            Repo.one(
              from(w in Row,
                where:
                  w.workspace_id == ^workspace_id and w.id == ^widget_id and
                    is_nil(w.archived_at),
                limit: 1
              )
            )

          cond do
            is_nil(existing) ->
              Repo.rollback(:not_found)

            existing.phase == target_phase and not is_nil(ui_ref) and existing.ui_ref == ui_ref ->
              {:idempotent, existing}

            existing.phase not in ["working", "pinned"] or existing.kind == "builtin" ->
              Repo.rollback(:not_found)

            is_integer(base_view_rev) and (existing.view_rev || 1) != base_view_rev ->
              Repo.rollback({:conflict, to_map(existing)})

            is_integer(expected_revision) and existing.revision != expected_revision ->
              Repo.rollback({:conflict, to_map(existing)})

            true ->
              next_title =
                cond do
                  is_binary(explicit_title) and explicit_title != "" ->
                    explicit_title

                  is_map(ui_payload) and
                      SalixStore.IntelligentUI.Compiler.cir_payload?(ui_payload) ->
                    SalixStore.IntelligentUI.Compiler.extract_title(ui_payload) || existing.title

                  is_map(ui_payload) and is_map(ui_payload["view"]) ->
                    DynamicUIView.extract_title(ui_payload["view"]) || existing.title

                  is_map(ui_payload) and is_binary(ui_payload["summary"]) and
                      String.trim(ui_payload["summary"]) != "" ->
                    String.slice(String.trim(ui_payload["summary"]), 0, 80)

                  true ->
                    existing.title
                end

              base_state =
                if is_map(extra_state) do
                  case validate_state_json(Map.merge(existing.state_json || %{}, extra_state)) do
                    {:ok, merged} -> merged
                    {:error, reason} -> Repo.rollback(reason)
                  end
                else
                  strip_legacy_owns_source(existing.state_json || %{})
                end

              rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)
              bump_view_rev? = not is_nil(ui_ref) or not is_nil(ui_payload)

              next_state =
                apply_content_origin_to_state(
                  existing,
                  base_state,
                  content_origin,
                  existing.phase != "working" and bump_view_rev?
                )

              final_loop_id = if not is_nil(loop_id), do: loop_id, else: existing.loop_id

              final_schedule_id =
                if not is_nil(schedule_id), do: schedule_id, else: existing.schedule_id

              final_ui_ref = ui_ref || existing.ui_ref
              final_ui_payload = ui_payload || existing.ui_payload

              next_kind =
                promote_bound_kind(
                  existing.kind,
                  final_loop_id,
                  final_schedule_id,
                  has_declarative_ui?(final_ui_ref, final_ui_payload)
                )

              resolved_source_conversation_id =
                resolve_loop_conversation_id(
                  workspace_id,
                  final_loop_id,
                  source_conversation_id
                )

              write_source_conv? =
                not is_nil(resolved_source_conversation_id) and
                  (is_nil(existing.source_conversation_id) or not is_nil(loop_id))

              set_fields =
                [
                  phase: target_phase,
                  title: next_title,
                  ui_ref: ui_ref,
                  ui_payload: ui_payload,
                  state_json: next_state,
                  revision: rev,
                  updated_at: now
                ] ++
                  if(next_kind != existing.kind, do: [kind: next_kind], else: []) ++
                  if(not is_nil(icon), do: [icon: icon], else: []) ++
                  if(not is_nil(loop_id), do: [loop_id: loop_id], else: []) ++
                  if(not is_nil(schedule_id), do: [schedule_id: schedule_id], else: []) ++
                  if(write_source_conv?,
                    do: [source_conversation_id: resolved_source_conversation_id],
                    else: []
                  ) ++
                  if(existing.phase == "working" and not is_nil(source_message_id),
                    do: [source_message_id: source_message_id],
                    else: []
                  )

              update_opts =
                if bump_view_rev?,
                  do: [set: set_fields, inc: [view_rev: 1]],
                  else: [set: set_fields]

              {_count, [updated]} =
                Repo.update_all(
                  from(w in Row,
                    where: w.workspace_id == ^workspace_id and w.id == ^widget_id,
                    select: w
                  ),
                  update_opts
                )

              assert_owns? = attr(attrs, "owns_source") == true

              detach_loop_id =
                if is_binary(existing.loop_id) and existing.loop_id != final_loop_id,
                  do: existing.loop_id,
                  else: nil

              detach_schedule_id =
                if is_binary(existing.schedule_id) and existing.schedule_id != final_schedule_id,
                  do: existing.schedule_id,
                  else: nil

              {attach_res, detach_res} =
                reconcile_sources_in_tx!(
                  workspace_id,
                  widget_id,
                  final_loop_id,
                  final_schedule_id,
                  assert_owns?,
                  now,
                  explicit_loop?: not is_nil(loop_id),
                  explicit_schedule?: not is_nil(schedule_id),
                  loop_changed?: not is_nil(loop_id) and final_loop_id != existing.loop_id,
                  schedule_changed?:
                    not is_nil(schedule_id) and final_schedule_id != existing.schedule_id,
                  detach_loop_id: detach_loop_id,
                  detach_schedule_id: detach_schedule_id
                )

              updated = apply_cleared_sources(updated, attach_res)

              {:updated, updated, attach_res, detach_res}
          end
        end)

      case result do
        {:ok, {:idempotent, row}} ->
          records = list_records_raw(workspace_id, widget_id)

          {:ok,
           row |> to_map() |> Map.put("records", records) |> attach_source_status(workspace_id)}

        {:ok, {:updated, row, attach_res, detach_res}} ->
          records = list_records_raw(workspace_id, widget_id)

          record =
            row
            |> to_map()
            |> Map.put("records", records)
            |> attach_source_status(workspace_id)
            |> maybe_put("source_resume_error", attach_res && attach_res.source_resume_error)
            |> maybe_put(
              "source_missing",
              if(attach_res && attach_res.source_missing, do: true, else: nil)
            )

          HomeEvents.broadcast(workspace_id, "widget.updated", %{
            "widget" => record,
            "widget_id" => record["id"],
            "space_id" => record["space_id"],
            "revision" => record["revision"]
          })

          dispatch_source_lifecycle_post_commit(attach_res, detach_res)

          {:ok, record}

        {:error, reason} ->
          {:error, reason}
      end
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def pin_working_placeholder(_workspace_id, _widget_id, _attrs),
    do: {:error, :invalid_arguments}

  @doc """
  Updates an active Widget (`title`, `icon`, `phase`, `size`, `space_id`, `sort_order`,
  `col`, `ui_ref`, `ui_payload`, `loop_id`, `schedule_id`, `state_json`).

  Concurrency:
  - `expected_revision`: fences any mutation against stale `revision`.
  - `base_view_rev`: fences content updates (`ui_ref`/`ui_payload`) against stale `view_rev`
    without colliding with Placement-only changes (spec §11.4).
  """
  @spec update(String.t(), String.t(), map()) ::
          {:ok, widget_record()} | {:error, term()}
  def update(workspace_id, widget_id, attrs)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(widget_id) and
             widget_id != "" and is_map(attrs) do
    with {:ok, updates, bump_view_rev?} <- validate_widget_patch(workspace_id, attrs),
         {:ok, content_origin} <-
           validate_optional_content_origin(attr(attrs, "content_origin")),
         {:ok, expected_revision} <- validate_expected_revision(attr(attrs, "expected_revision")),
         {:ok, base_view_rev} <- validate_expected_revision(attr(attrs, "base_view_rev")) do
      now = now_ms()
      target_space_id = Keyword.get(updates, :space_id)

      result =
        Repo.transaction(fn ->
          HomeSpaces.lock_workspace!(workspace_id, now)

          if is_binary(target_space_id) do
            unless space_active?(workspace_id, target_space_id) do
              Repo.rollback(:space_not_found)
            end

            count =
              from(w in Row,
                where:
                  w.workspace_id == ^workspace_id and w.space_id == ^target_space_id and
                    w.id != ^widget_id and is_nil(w.archived_at) and w.phase != "archived",
                select: count(w.id)
              )
              |> Repo.one()

            if count >= @max_widgets_per_space do
              Repo.rollback(:widget_limit_reached)
            end
          end

          base_query =
            from(w in Row,
              where:
                w.workspace_id == ^workspace_id and w.id == ^widget_id and is_nil(w.archived_at)
            )

          case Repo.one(from(w in base_query, limit: 1)) do
            nil ->
              Repo.rollback(:not_found)

            %Row{} = existing ->
              rev_mismatch? =
                is_integer(expected_revision) and existing.revision != expected_revision

              view_rev_mismatch? =
                is_integer(base_view_rev) and (existing.view_rev || 1) != base_view_rev

              if rev_mismatch? or view_rev_mismatch? do
                Repo.rollback({:conflict, to_map(existing)})
              end

              rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)

              final_loop_id =
                if Keyword.has_key?(updates, :loop_id),
                  do: Keyword.get(updates, :loop_id),
                  else: existing.loop_id

              final_schedule_id =
                if Keyword.has_key?(updates, :schedule_id),
                  do: Keyword.get(updates, :schedule_id),
                  else: existing.schedule_id

              final_ui_ref =
                if Keyword.has_key?(updates, :ui_ref),
                  do: Keyword.get(updates, :ui_ref),
                  else: existing.ui_ref

              final_ui_payload =
                if Keyword.has_key?(updates, :ui_payload),
                  do: Keyword.get(updates, :ui_payload),
                  else: existing.ui_payload

              next_kind =
                promote_bound_kind(
                  existing.kind,
                  final_loop_id,
                  final_schedule_id,
                  has_declarative_ui?(final_ui_ref, final_ui_payload)
                )

              loop_source_conv_id =
                if Keyword.has_key?(updates, :loop_id) and is_binary(final_loop_id) and
                     final_loop_id != "" do
                  resolve_loop_conversation_id(workspace_id, final_loop_id, nil)
                else
                  nil
                end

              # Never let PATCH on an untouched ephemeral preset widget persist
              # client-echoed per-viewer projection counters into shared state_json.
              ephemeral_unedited_patch? =
                existing.seed_key in @ephemeral_seed_keys and
                  (existing.view_rev || 1) <= 1 and
                  is_nil(existing.ui_ref) and
                  not bump_view_rev?

              updates =
                if ephemeral_unedited_patch? and Keyword.has_key?(updates, :state_json) do
                  incoming_state = Keyword.get(updates, :state_json) || %{}

                  allowed_patch =
                    Map.take(
                      incoming_state,
                      ~w(kept removed_at _refreshed_at _ephemeral_view_rev)
                    )

                  Keyword.put(
                    updates,
                    :state_json,
                    Map.merge(existing.state_json || %{}, allowed_patch)
                  )
                else
                  updates
                end

              updates =
                apply_content_origin_to_updates(
                  updates,
                  existing,
                  content_origin,
                  existing.phase != "working" and bump_view_rev?
                )

              set_fields =
                updates
                |> preserve_existing_provenance_in_patch(existing)
                |> then(fn kw ->
                  if next_kind != existing.kind, do: Keyword.put(kw, :kind, next_kind), else: kw
                end)
                |> then(fn kw ->
                  if is_binary(loop_source_conv_id),
                    do: Keyword.put(kw, :source_conversation_id, loop_source_conv_id),
                    else: kw
                end)
                |> Keyword.put(:updated_at, now)
                |> Keyword.put(:revision, rev)

              inc_fields = if bump_view_rev?, do: [view_rev: 1], else: []

              update_opts =
                if inc_fields == [],
                  do: [set: set_fields],
                  else: [set: set_fields, inc: inc_fields]

              final_space_id = Keyword.get(updates, :space_id, existing.space_id)
              final_sort_order = Keyword.get(updates, :sort_order, existing.sort_order)
              final_col = Keyword.get(updates, :col, existing.col)
              final_size = Keyword.get(updates, :size, existing.size)

              placement_or_size_changed? =
                final_space_id != existing.space_id or
                  final_sort_order != existing.sort_order or
                  final_col != existing.col or
                  final_size != existing.size

              shifted_rows =
                if placement_or_size_changed? do
                  residents =
                    from(w in Row,
                      where:
                        w.workspace_id == ^workspace_id and w.space_id == ^final_space_id and
                          w.id != ^widget_id and is_nil(w.archived_at),
                      order_by: [asc: w.sort_order, asc: w.col, asc: w.created_at]
                    )
                    |> Repo.all()

                  evacuate_slot_collision_in_tx!(
                    workspace_id,
                    residents,
                    final_space_id,
                    final_sort_order,
                    final_col,
                    final_size,
                    rev,
                    now
                  )
                else
                  []
                end

              {_count, [row]} =
                Repo.update_all(
                  from(w in base_query, select: w),
                  update_opts
                )

              source_changed? =
                Keyword.has_key?(updates, :loop_id) or Keyword.has_key?(updates, :schedule_id)

              assert_owns? = attr(attrs, "owns_source") == true

              detach_loop_id =
                if is_binary(existing.loop_id) and existing.loop_id != final_loop_id,
                  do: existing.loop_id,
                  else: nil

              detach_schedule_id =
                if is_binary(existing.schedule_id) and existing.schedule_id != final_schedule_id,
                  do: existing.schedule_id,
                  else: nil

              {attach_res, detach_res} =
                reconcile_sources_in_tx!(
                  workspace_id,
                  widget_id,
                  final_loop_id,
                  final_schedule_id,
                  assert_owns?,
                  now,
                  run_attach?: source_changed? or assert_owns?,
                  explicit_loop?: Keyword.has_key?(updates, :loop_id),
                  explicit_schedule?: Keyword.has_key?(updates, :schedule_id),
                  loop_changed?:
                    Keyword.has_key?(updates, :loop_id) and final_loop_id != existing.loop_id,
                  schedule_changed?:
                    Keyword.has_key?(updates, :schedule_id) and
                      final_schedule_id != existing.schedule_id,
                  detach_loop_id: detach_loop_id,
                  detach_schedule_id: detach_schedule_id
                )

              row = apply_cleared_sources(row, attach_res)

              {row, shifted_rows, attach_res, detach_res}
          end
        end)

      case result do
        {:ok, {row, shifted_rows, attach_res, detach_res}} ->
          if shifted_rows != [] do
            HomeEvents.broadcast(workspace_id, "widgets.reordered", %{
              "widgets" => rows_to_maps(workspace_id, shifted_rows),
              "revision" => row.revision
            })
          end

          records = list_records_raw(workspace_id, widget_id)

          record =
            row
            |> to_map()
            |> Map.put("records", records)
            |> attach_source_status(workspace_id)
            |> maybe_put("source_resume_error", attach_res && attach_res.source_resume_error)
            |> maybe_put(
              "source_missing",
              if(attach_res && attach_res.source_missing, do: true, else: nil)
            )

          event_type =
            if Keyword.keys(updates) == [:state_json],
              do: "widget.state_updated",
              else: "widget.updated"

          HomeEvents.broadcast(workspace_id, event_type, %{
            "widget" => record,
            "widget_id" => record["id"],
            "space_id" => record["space_id"],
            "revision" => record["revision"]
          })

          dispatch_source_lifecycle_post_commit(attach_res, detach_res)

          {:ok, record}

        {:error, reason} ->
          {:error, reason}
      end
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def update(_workspace_id, _widget_id, _attrs), do: {:error, :invalid_arguments}

  @doc """
  Atomically creates/updates/restarts a Loop via `loop_op_fun` and reconciles
  HomeWidget bindings in a single Postgres transaction under the strict global
  lock order:
  `HomeSpaces.lock_workspace!` -> `pg_advisory_xact_lock("agent_loops:" <> workspace_id)`
  -> `agent_loops FOR UPDATE`.

  - When `target_widget_id` is given: refuses missing, archived, builtin,
    active-schedule-bound, manually-paused, or independently-bound widgets
    before executing `loop_op_fun` (zero orphan Loop rows on failure).
    When replacing an owned Loop (`allow_replace_owned: true`):
    if zero remaining active widgets reference the old Loop, ends it in-tx;
    if shared widgets still reference it, transfers `owned_by_widget_id` to the
    first remaining active widget (`created_at ASC, id ASC`).
  - When restarting an ended Loop (`{new_loop, old_ended_id}`):
    - `detach_widget: true` clears `loop_id` (and matching `source_conversation_id`)
      on active widgets referencing `old_ended_id`.
    - Cross-widget rebind (`target_widget_id` has `loop_id != old_ended_id`)
      clears old widgets referencing `old_ended_id` instead of migrating them.
    - In-place / standalone restart migrates active widgets referencing
      `old_ended_id` to `new_loop["id"]`.
  """
  @spec bind_or_restart_loop(String.t(), String.t() | nil, (-> term()), keyword()) ::
          {:ok,
           %{
             loop: map(),
             widget: widget_record() | nil,
             ended_old_loop: map() | nil
           }}
          | {:error, term()}
  def bind_or_restart_loop(workspace_id, target_widget_id, loop_op_fun, opts \\ [])
      when is_binary(workspace_id) and workspace_id != "" and
             (is_nil(target_widget_id) or
                (is_binary(target_widget_id) and target_widget_id != "")) and
             is_function(loop_op_fun, 0) and is_list(opts) do
    now = Keyword.get(opts, :now) || now_ms()
    task_conv_id = Keyword.get(opts, :task_conversation_id)
    allow_replace_owned = Keyword.get(opts, :allow_replace_owned, false)
    detach_widget? = Keyword.get(opts, :detach_widget, false)

    result =
      Repo.transaction(fn ->
        HomeSpaces.lock_workspace!(workspace_id, now)

        widget =
          if is_binary(target_widget_id) do
            w =
              Repo.one(
                from(w in Row,
                  where: w.workspace_id == ^workspace_id and w.id == ^target_widget_id,
                  limit: 1
                )
              )

            cond do
              is_nil(w) ->
                Repo.rollback(:not_found)

              not is_nil(w.archived_at) or w.phase == "archived" ->
                Repo.rollback(:widget_archived)

              w.kind == "builtin" ->
                Repo.rollback(
                  {:invalid_field, "target_widget_id", "cannot bind a loop to a builtin widget"}
                )

              true ->
                w
            end
          else
            nil
          end

        Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
          "agent_loops:" <> workspace_id
        ])

        {replaceable_old_loop, clear_dead_schedule?} =
          if not is_nil(widget) do
            old_loop =
              if is_binary(widget.loop_id) and widget.loop_id != "" do
                Repo.one(
                  from(l in Loops.Row,
                    where: l.id == ^widget.loop_id and l.group_id == ^workspace_id,
                    lock: "FOR UPDATE"
                  )
                )
              else
                nil
              end

            same_task_live_loop? =
              match?(
                %Loops.Row{status: status} when status in ["pending", "active", "paused"],
                old_loop
              ) and
                is_binary(task_conv_id) and task_conv_id != "" and
                old_loop.task_conversation_id == task_conv_id

            has_sched? = is_binary(widget.schedule_id) and widget.schedule_id != ""
            live_sched? = has_sched? and live_schedule_exists?(widget.schedule_id)

            if not same_task_live_loop? and live_sched? do
              Repo.rollback(:already_bound)
            end

            replaceable =
              case old_loop do
                %Loops.Row{status: status} = existing_loop
                when status in ["pending", "active", "paused"] ->
                  owned_by_widget? =
                    is_map(existing_loop.config) and
                      existing_loop.config["owned_by_widget_id"] == target_widget_id

                  manually_paused? =
                    status == "paused" and existing_loop.paused_by in ["user", "admin"]

                  replaceable_by_policy? = allow_replace_owned == true and not manually_paused?

                  cond do
                    same_task_live_loop? -> nil
                    owned_by_widget? and replaceable_by_policy? -> existing_loop
                    true -> Repo.rollback(:already_bound)
                  end

                _ ->
                  nil
              end

            {replaceable, has_sched? and not live_sched?}
          else
            {nil, false}
          end

        {new_loop, old_ended_id, old_owner_widget_id} =
          case loop_op_fun.() do
            %{
              loop: %{} = loop_rec,
              old_ended_id: ended_id,
              old_owner_widget_id: old_owner
            } ->
              {loop_rec, ended_id, old_owner}

            %{} = loop_rec ->
              {loop_rec, nil, nil}

            {:error, reason} ->
              Repo.rollback(reason)
          end

        new_loop_id = new_loop["id"]

        loop_conv_id =
          if is_binary(new_loop["task_conversation_id"]) and
               new_loop["task_conversation_id"] != "",
             do: new_loop["task_conversation_id"],
             else: nil

        restarted? =
          is_binary(old_ended_id) and old_ended_id != "" and old_ended_id != new_loop_id

        {final_new_loop, updated_widget, broadcast_rows} =
          if not is_nil(widget) do
            effective_schedule_id = if(clear_dead_schedule?, do: nil, else: widget.schedule_id)

            next_kind =
              promote_bound_kind(
                widget.kind,
                new_loop_id,
                effective_schedule_id,
                has_declarative_ui?(widget.ui_ref, widget.ui_payload)
              )

            cross_widget_rebind? = restarted? and widget.loop_id != old_ended_id

            in_place_restart? =
              restarted? and widget.loop_id == old_ended_id and not detach_widget?

            {sibling_migrate_ids, clear_old_ids} =
              cond do
                in_place_restart? ->
                  workspace_id
                  |> active_widgets_for_loop_ordered(old_ended_id, target_widget_id)
                  |> split_widgets_by_live_schedule()

                cross_widget_rebind? ->
                  ids =
                    workspace_id
                    |> active_widgets_for_loop_ordered(old_ended_id, target_widget_id)
                    |> Enum.map(&elem(&1, 0))

                  {[], ids}

                true ->
                  {[], []}
              end

            widget_changed? =
              widget.loop_id != new_loop_id or
                clear_dead_schedule? or
                next_kind != widget.kind or
                (is_binary(loop_conv_id) and widget.source_conversation_id != loop_conv_id)

            rev =
              if widget_changed? or sibling_migrate_ids != [] or clear_old_ids != [] do
                HomeSpaces.bump_workspace_revision!(workspace_id, now)
              else
                widget.revision
              end

            next_widget =
              if widget_changed? do
                set_fields =
                  [loop_id: new_loop_id, revision: rev, updated_at: now] ++
                    if(clear_dead_schedule?, do: [schedule_id: nil], else: []) ++
                    if(next_kind != widget.kind, do: [kind: next_kind], else: []) ++
                    if(is_binary(loop_conv_id),
                      do: [source_conversation_id: loop_conv_id],
                      else: []
                    )

                {_count, [row]} =
                  Repo.update_all(
                    from(w in Row,
                      where: w.workspace_id == ^workspace_id and w.id == ^target_widget_id,
                      select: w
                    ),
                    set: set_fields
                  )

                row
              else
                widget
              end

            migrated_rows =
              migrate_widgets_to_loop_in_tx(
                workspace_id,
                sibling_migrate_ids,
                new_loop_id,
                loop_conv_id,
                rev,
                now
              )

            cleared_rows =
              clear_widgets_loop_in_tx(workspace_id, clear_old_ids, loop_conv_id, rev, now)

            rows_to_broadcast =
              if(widget_changed?, do: [next_widget], else: []) ++ migrated_rows ++ cleared_rows

            {new_loop, next_widget, rows_to_broadcast}
          else
            cond do
              not restarted? ->
                {new_loop, nil, []}

              detach_widget? ->
                affected_ids =
                  workspace_id
                  |> active_widgets_for_loop_ordered(old_ended_id)
                  |> Enum.map(&elem(&1, 0))

                rows_to_broadcast =
                  if affected_ids != [] do
                    rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)
                    clear_widgets_loop_in_tx(workspace_id, affected_ids, loop_conv_id, rev, now)
                  else
                    []
                  end

                {new_loop, nil, rows_to_broadcast}

              true ->
                {remaining_active, skipped_with_live_sched} =
                  workspace_id
                  |> active_widgets_for_loop_ordered(old_ended_id)
                  |> split_widgets_by_live_schedule()

                rows_to_broadcast =
                  if remaining_active != [] or skipped_with_live_sched != [] do
                    rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)

                    migrated =
                      migrate_widgets_to_loop_in_tx(
                        workspace_id,
                        remaining_active,
                        new_loop_id,
                        loop_conv_id,
                        rev,
                        now
                      )

                    cleared =
                      clear_widgets_loop_in_tx(
                        workspace_id,
                        skipped_with_live_sched,
                        loop_conv_id,
                        rev,
                        now
                      )

                    migrated ++ cleared
                  else
                    []
                  end

                stamped_loop =
                  if is_binary(old_owner_widget_id) and old_owner_widget_id != "" do
                    next_owner =
                      cond do
                        old_owner_widget_id in remaining_active -> old_owner_widget_id
                        match?([_ | _], remaining_active) -> hd(remaining_active)
                        true -> nil
                      end

                    if is_binary(next_owner) do
                      stamp_loop_owner_in_tx!(
                        workspace_id,
                        new_loop,
                        next_owner,
                        now
                      )
                    else
                      new_loop
                    end
                  else
                    new_loop
                  end

                {stamped_loop, nil, rows_to_broadcast}
            end
          end

        ended_old_loop =
          if not is_nil(replaceable_old_loop) and replaceable_old_loop.id != new_loop_id do
            remaining_widget_ids =
              workspace_id
              |> active_widgets_for_loop_ordered(replaceable_old_loop.id)
              |> Enum.map(&elem(&1, 0))

            case remaining_widget_ids do
              [] ->
                end_loop_row_in_tx!(workspace_id, replaceable_old_loop, "replaced", now)

              [next_owner_widget_id | _] ->
                transfer_loop_owner_in_tx!(
                  workspace_id,
                  replaceable_old_loop,
                  target_widget_id,
                  next_owner_widget_id,
                  now
                )

                nil
            end
          else
            nil
          end

        {final_new_loop, updated_widget, broadcast_rows, ended_old_loop}
      end)

    case result do
      {:ok, {final_new_loop, updated_widget, broadcast_rows, ended_old_loop}} ->
        updated_map =
          if updated_widget,
            do: enrich_widget_for_broadcast(workspace_id, updated_widget),
            else: nil

        Enum.each(broadcast_rows, fn row ->
          record =
            if updated_map && row.id == updated_map["id"],
              do: updated_map,
              else: enrich_widget_for_broadcast(workspace_id, row)

          HomeEvents.broadcast(workspace_id, "widget.updated", %{
            "widget" => record,
            "widget_id" => record["id"],
            "space_id" => record["space_id"],
            "revision" => record["revision"]
          })
        end)

        {:ok,
         %{
           loop: final_new_loop,
           widget: updated_map,
           ended_old_loop: ended_old_loop
         }}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp stamp_loop_owner_in_tx!(
         workspace_id,
         %{"id" => loop_id} = loop_record,
         owner_widget_id,
         now
       ) do
    next_cfg =
      (loop_record["config"] || %{})
      |> Map.put("owned_by_widget_id", owner_widget_id)
      |> Map.put("owned_by_workspace_id", workspace_id)

    {1, [updated_row]} =
      Repo.update_all(
        from(l in Loops.Row,
          where: l.id == ^loop_id and l.group_id == ^workspace_id,
          select: l
        ),
        set: [config: next_cfg, updated_at: now]
      )

    Loops.to_record(updated_row)
  end

  defp transfer_loop_owner_in_tx!(
         workspace_id,
         %Loops.Row{} = loop_row,
         from_widget_id,
         next_owner_widget_id,
         now
       ) do
    old_cfg = loop_row.config || %{}

    if old_cfg["owned_by_widget_id"] == from_widget_id do
      next_cfg =
        old_cfg
        |> Map.put("owned_by_widget_id", next_owner_widget_id)
        |> Map.put("owned_by_workspace_id", workspace_id)

      Repo.update_all(
        from(l in Loops.Row,
          where: l.id == ^loop_row.id and l.group_id == ^workspace_id
        ),
        set: [config: next_cfg, updated_at: now]
      )
    end
  end

  defp transfer_schedule_owner_in_tx!(
         workspace_id,
         %Schedules.Row{} = sched_row,
         from_widget_id,
         next_owner_widget_id,
         now
       ) do
    existing_attrs = sched_row.attrs || %{}

    if existing_attrs["owned_by_widget_id"] == from_widget_id do
      next_attrs =
        existing_attrs
        |> Map.put("owned_by_widget_id", next_owner_widget_id)
        |> Map.put("owned_by_workspace_id", workspace_id)

      Repo.update_all(
        from(s in Schedules.Row, where: s.id == ^sched_row.id),
        set: [attrs: next_attrs, updated_at: now]
      )
    end
  end

  defp active_widgets_for_loop_ordered(workspace_id, loop_id, exclude_widget_id \\ nil) do
    base =
      from(w in Row,
        where:
          w.workspace_id == ^workspace_id and w.loop_id == ^loop_id and
            is_nil(w.archived_at) and w.phase != "archived",
        order_by: [asc: w.created_at, asc: w.id],
        select: {w.id, w.schedule_id}
      )

    query =
      if is_binary(exclude_widget_id),
        do: from(w in base, where: w.id != ^exclude_widget_id),
        else: base

    Repo.all(query)
  end

  defp split_widgets_by_live_schedule(widget_rows) do
    sched_ids =
      widget_rows
      |> Enum.map(&elem(&1, 1))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    live_sched_ids =
      if sched_ids == [] do
        MapSet.new()
      else
        from(s in Schedules.Row,
          where: s.id in ^sched_ids and s.status in ["active", "paused"],
          select: s.id
        )
        |> Repo.all()
        |> MapSet.new()
      end

    {skipped, migratable} =
      Enum.split_with(widget_rows, fn {_id, sched_id} ->
        is_binary(sched_id) and MapSet.member?(live_sched_ids, sched_id)
      end)

    {Enum.map(migratable, &elem(&1, 0)), Enum.map(skipped, &elem(&1, 0))}
  end

  defp active_widget_ids_for_schedule_ordered(workspace_id, schedule_id) do
    from(w in Row,
      where:
        w.workspace_id == ^workspace_id and w.schedule_id == ^schedule_id and
          is_nil(w.archived_at) and w.phase != "archived",
      order_by: [asc: w.created_at, asc: w.id],
      select: w.id
    )
    |> Repo.all()
  end

  defp migrate_widgets_to_loop_in_tx(_workspace_id, [], _new_loop_id, _loop_conv_id, _rev, _now),
    do: []

  defp migrate_widgets_to_loop_in_tx(workspace_id, ids, new_loop_id, loop_conv_id, rev, now) do
    {_count, rows} =
      Repo.update_all(
        from(w in Row,
          where: w.workspace_id == ^workspace_id and w.id in ^ids,
          select: w
        ),
        set:
          [loop_id: new_loop_id, revision: rev, updated_at: now] ++
            if(is_binary(loop_conv_id),
              do: [source_conversation_id: loop_conv_id],
              else: []
            )
      )

    rows
  end

  defp clear_widgets_loop_in_tx(_workspace_id, [], _loop_conv_id, _rev, _now), do: []

  defp clear_widgets_loop_in_tx(workspace_id, ids, loop_conv_id, rev, now) do
    if is_binary(loop_conv_id) and loop_conv_id != "" do
      {_count, rows} =
        Repo.update_all(
          from(w in Row,
            where: w.workspace_id == ^workspace_id and w.id in ^ids,
            update: [
              set: [
                loop_id: nil,
                source_conversation_id:
                  fragment(
                    "CASE WHEN ? = ? THEN NULL ELSE ? END",
                    w.source_conversation_id,
                    ^loop_conv_id,
                    w.source_conversation_id
                  ),
                revision: ^rev,
                updated_at: ^now
              ]
            ],
            select: w
          ),
          []
        )

      rows
    else
      {_count, rows} =
        Repo.update_all(
          from(w in Row,
            where: w.workspace_id == ^workspace_id and w.id in ^ids,
            select: w
          ),
          set: [loop_id: nil, revision: rev, updated_at: now]
        )

      rows
    end
  end

  defp end_loop_row_in_tx!(workspace_id, %Loops.Row{} = row, ended_reason, now) do
    settle? = is_binary(row.task_conversation_id)

    {1, [ended_row]} =
      Repo.update_all(
        from(l in Loops.Row,
          where: l.id == ^row.id and l.group_id == ^workspace_id,
          select: l
        ),
        set: [
          status: "ended",
          paused_by: nil,
          ended_at: now,
          ended_reason: ended_reason,
          next_run_at: nil,
          object_id: nil,
          task_settle_pending: settle?,
          updated_at: now
        ]
      )

    Loops.to_record(ended_row)
  end

  defp live_schedule_exists?(schedule_id) when is_binary(schedule_id) and schedule_id != "" do
    from(s in Schedules.Row,
      where: s.id == ^schedule_id and s.status in ["active", "paused"],
      limit: 1
    )
    |> Repo.exists?()
  end

  defp live_schedule_exists?(_schedule_id), do: false

  @doc """
  Atomically creates (or read-only deduplicates) a widget-owned Schedule and
  binds it to `widget_id` in a single Postgres transaction under lock order
  `HomeSpaces.lock_workspace!` -> `agent_loops` advisory lock (when checking an
  existing loop) -> `schedules FOR UPDATE` (ascending ID order).

  - Refuses missing, archived, builtin, or pending/active/paused-loop-bound
    widgets before inserting any row; clears any stale ended `loop_id` pointer
    atomically when taking over the widget.
  - On dedupe collision (`sched_record["id"]` already exists): strictly read-only;
    verifies owner (`agent_id` + `session_id`), target ownership
    (`owned_by_widget_id == widget_id`), active binding (`w.schedule_id == existing.id`),
    `existing.status == "active"`, and core spec (`prompt`, `interval_minutes`,
    `cron`, `timezone`); never resumes or mutates the existing Schedule or widget.
  - On new insert: rejects any already-bound active or paused Schedule
    (`:already_bound`) unless `opts[:replace_schedule_id]` explicitly matches
    `existing_bound.id` and `existing_bound` is exclusively owned by `widget_id`;
    deletes the replaced Schedule when zero remaining active widgets reference it,
    or transfers `owned_by_widget_id` to the earliest remaining active sharer.
  """
  @spec bind_new_schedule(String.t(), String.t(), map(), integer(), keyword()) ::
          {:ok, {:created, map(), widget_record()}}
          | {:ok, {:deduplicated, map(), nil}}
          | {:error, term()}
  def bind_new_schedule(
        workspace_id,
        widget_id,
        %{"id" => sched_id} = sched_record,
        next_fire_at,
        opts \\ []
      )
      when is_binary(workspace_id) and workspace_id != "" and is_binary(widget_id) and
             widget_id != "" and is_binary(sched_id) and sched_id != "" and
             is_integer(next_fire_at) and is_list(opts) do
    now = Keyword.get(opts, :now) || now_ms()
    replace_schedule_id = Keyword.get(opts, :replace_schedule_id)
    expected_widget_revision = Keyword.get(opts, :expected_widget_revision)

    result =
      Repo.transaction(fn ->
        HomeSpaces.lock_workspace!(workspace_id, now)

        widget =
          Repo.one(
            from(w in Row,
              where: w.workspace_id == ^workspace_id and w.id == ^widget_id,
              limit: 1
            )
          )

        cond do
          is_nil(widget) ->
            Repo.rollback(:not_found)

          not is_nil(widget.archived_at) or widget.phase == "archived" ->
            Repo.rollback(:widget_archived)

          widget.kind == "builtin" ->
            Repo.rollback(
              {:invalid_field, "target_widget_id", "cannot bind a schedule to a builtin widget"}
            )

          true ->
            :ok
        end

        {clear_dead_loop?, dead_loop_conv_id} =
          if is_binary(widget.loop_id) and widget.loop_id != "" do
            Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
              "agent_loops:" <> workspace_id
            ])

            case Repo.one(
                   from(l in Loops.Row,
                     where: l.id == ^widget.loop_id and l.group_id == ^workspace_id,
                     limit: 1
                   )
                 ) do
              %Loops.Row{status: status} when status in ["pending", "active", "paused"] ->
                Repo.rollback(:already_bound)

              %Loops.Row{task_conversation_id: conv_id} ->
                {true, conv_id}

              nil ->
                {true, nil}
            end
          else
            {false, nil}
          end

        ids_to_lock =
          [sched_id, widget.schedule_id]
          |> Enum.filter(&(is_binary(&1) and &1 != ""))
          |> Enum.uniq()
          |> Enum.sort()

        locked_by_id =
          from(s in Schedules.Row,
            where: s.id in ^ids_to_lock,
            order_by: [asc: s.id],
            lock: "FOR UPDATE"
          )
          |> Repo.all()
          |> Map.new(&{&1.id, &1})

        existing_by_id = Map.get(locked_by_id, sched_id)

        existing_bound =
          if is_binary(widget.schedule_id) and widget.schedule_id != "",
            do: Map.get(locked_by_id, widget.schedule_id),
            else: nil

        case existing_by_id do
          %Schedules.Row{} = existing ->
            existing_attrs = existing.attrs || %{}

            cond do
              existing.agent_id != sched_record["agent_id"] or
                  existing.session_id != sched_record["session_id"] ->
                Repo.rollback(:already_exists)

              existing_attrs["owned_by_widget_id"] != widget_id ->
                Repo.rollback({:conflict, :dedupe_target_mismatch})

              widget.schedule_id != existing.id ->
                Repo.rollback({:conflict, :already_bound})

              not schedule_spec_matches?(existing, sched_record) ->
                Repo.rollback({:conflict, :dedupe_spec_mismatch})

              existing.status != "active" ->
                Repo.rollback({:conflict, :schedule_not_active})

              true ->
                {:deduplicated, Schedules.to_record(existing), nil}
            end

          nil ->
            has_replace? = is_binary(replace_schedule_id) and replace_schedule_id != ""

            cond do
              has_replace? and not is_integer(expected_widget_revision) ->
                Repo.rollback(
                  {:invalid_field, "expected_revision",
                   "replace_schedule_id requires expected_revision"}
                )

              is_integer(expected_widget_revision) and widget.revision != expected_widget_revision ->
                Repo.rollback({:conflict, :stale_widget_revision})

              true ->
                :ok
            end

            replacing_bound? =
              cond do
                has_replace? ->
                  allowed_replace? =
                    not is_nil(existing_bound) and
                      existing_bound.id == replace_schedule_id and
                      Schedules.widget_ownable?(existing_bound) and
                      get_in(existing_bound.attrs || %{}, ["owned_by_widget_id"]) == widget_id

                  unless allowed_replace? do
                    Repo.rollback({:conflict, :replace_mismatch})
                  end

                  true

                not is_nil(existing_bound) and existing_bound.status in ["active", "paused"] and
                    existing_bound.id != sched_id ->
                  Repo.rollback(:already_bound)

                true ->
                  false
              end

            canonical_sched = Schedules.insert_in_tx!(sched_record, next_fire_at)
            rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)

            effective_loop_id = if(clear_dead_loop?, do: nil, else: widget.loop_id)

            next_kind =
              promote_bound_kind(
                widget.kind,
                effective_loop_id,
                sched_id,
                has_declarative_ui?(widget.ui_ref, widget.ui_payload)
              )

            clear_source_conv? =
              clear_dead_loop? and is_binary(dead_loop_conv_id) and dead_loop_conv_id != "" and
                widget.source_conversation_id == dead_loop_conv_id

            set_fields =
              [schedule_id: sched_id, revision: rev, updated_at: now] ++
                if(clear_dead_loop?, do: [loop_id: nil], else: []) ++
                if(clear_source_conv?, do: [source_conversation_id: nil], else: []) ++
                if(next_kind != widget.kind, do: [kind: next_kind], else: [])

            {_count, [updated_widget]} =
              Repo.update_all(
                from(w in Row,
                  where: w.workspace_id == ^workspace_id and w.id == ^widget_id,
                  select: w
                ),
                set: set_fields
              )

            if replacing_bound? do
              case active_widget_ids_for_schedule_ordered(workspace_id, existing_bound.id) do
                [] ->
                  Repo.delete_all(from(s in Schedules.Row, where: s.id == ^existing_bound.id))

                [next_owner_widget_id | _] ->
                  transfer_schedule_owner_in_tx!(
                    workspace_id,
                    existing_bound,
                    widget_id,
                    next_owner_widget_id,
                    now
                  )
              end
            end

            {:created, canonical_sched, updated_widget}
        end
      end)

    case result do
      {:ok, {:created, canonical_sched, updated_widget}} ->
        widget_map = enrich_widget_for_broadcast(workspace_id, updated_widget)

        HomeEvents.broadcast(workspace_id, "widget.updated", %{
          "widget" => widget_map,
          "widget_id" => widget_map["id"],
          "space_id" => widget_map["space_id"],
          "revision" => widget_map["revision"]
        })

        {:ok, {:created, canonical_sched, widget_map}}

      {:ok, {:deduplicated, latest_record, nil}} ->
        {:ok, {:deduplicated, latest_record, nil}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp schedule_spec_matches?(%Schedules.Row{} = existing, sched_record) do
    existing.prompt == sched_record["prompt"] and
      existing.interval_minutes == sched_record["interval_minutes"] and
      existing.cron == sched_record["cron"] and
      (existing.timezone || "UTC") == (sched_record["timezone"] || "UTC")
  end

  @doc """
  Atomically reaps a `widget_archived`-paused Loop past `cutoff_ms` under the
  global lock order (`HomeSpaces.lock_workspace!` -> `agent_loops` advisory lock
  -> `agent_loops FOR UPDATE`), re-verifying inside the lock that zero active
  HomeWidgets reference `loop_id`.
  """
  @spec reap_widget_archived_loop(String.t(), String.t(), integer()) ::
          {:ok, :ended, map()} | {:ok, :unchanged} | {:error, term()}
  def reap_widget_archived_loop(workspace_id, loop_id, cutoff_ms)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(loop_id) and
             loop_id != "" and is_integer(cutoff_ms) do
    now = now_ms()

    Repo.transaction(fn ->
      HomeSpaces.lock_workspace!(workspace_id, now)

      Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
        "agent_loops:" <> workspace_id
      ])

      case Repo.one(
             from(l in Loops.Row,
               where: l.id == ^loop_id and l.group_id == ^workspace_id,
               lock: "FOR UPDATE"
             )
           ) do
        %Loops.Row{status: "paused", paused_by: "widget_archived"} = row ->
          cfg = row.config || %{}
          paused_at = cfg["paused_at"] || row.updated_at || 0

          if is_integer(paused_at) and paused_at <= cutoff_ms and
               active_loop_ref_count(workspace_id, loop_id) == 0 do
            {:ended, end_loop_row_in_tx!(workspace_id, row, "widget_archived", now)}
          else
            :unchanged
          end

        _ ->
          :unchanged
      end
    end)
    |> case do
      {:ok, {:ended, record}} -> {:ok, :ended, record}
      {:ok, :unchanged} -> {:ok, :unchanged}
      {:error, reason} -> {:error, reason}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  @doc """
  Atomically reaps a `widget_archived`-paused Schedule past `cutoff_ms` under
  the workspace lock, resolving `owned_by_workspace_id` when `workspace_id` is
  omitted and never deleting unlocked. Propagates store errors.
  """
  @spec reap_widget_archived_schedule(String.t() | nil, String.t(), integer()) ::
          :ok | {:error, term()}
  def reap_widget_archived_schedule(workspace_id, schedule_id, cutoff_ms)
      when is_binary(schedule_id) and schedule_id != "" and is_integer(cutoff_ms) do
    resolved_workspace_id =
      cond do
        is_binary(workspace_id) and workspace_id != "" ->
          {:ok, workspace_id}

        true ->
          case Schedules.get(schedule_id) do
            {:ok, %{"owned_by_workspace_id" => ws}} when is_binary(ws) and ws != "" ->
              {:ok, ws}

            {:ok, _other} ->
              :skip

            {:error, :not_found} ->
              :skip

            {:error, reason} ->
              {:error, reason}
          end
      end

    case resolved_workspace_id do
      {:ok, ws_id} ->
        now = now_ms()

        case Repo.transaction(fn ->
               HomeSpaces.lock_workspace!(ws_id, now)

               if active_schedule_ref_count(ws_id, schedule_id) == 0 do
                 case Schedules.delete_widget_archived_if_still_paused(schedule_id, cutoff_ms) do
                   :ok -> :ok
                   {:error, :not_found} -> :unchanged
                   {:error, reason} -> Repo.rollback(reason)
                 end
               else
                 :unchanged
               end
             end) do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, reason}
        end

      :skip ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp enrich_widget_for_broadcast(workspace_id, row) do
    records = list_records_raw(workspace_id, row.id)

    row
    |> to_map()
    |> Map.put("records", records)
    |> attach_source_status(workspace_id)
  end

  @doc """
  Upserts one or more persistent interaction records (`Record { widget_id, key, value, updated_at, by }`)
  on `widget_id`, and merges scalar values into `state_json` for backward compatibility.
  A `nil` value clears its key: the record is gone, and a later reader finds none.
  Records survive `view_rev` content upgrades (spec §9.3 & §11.1).
  """
  @spec upsert_records(String.t(), String.t(), map(), String.t()) ::
          {:ok, %{widget: widget_record(), records: [map()]}} | {:error, term()}
  def upsert_records(workspace_id, widget_id, entries, by \\ "user")

  def upsert_records(workspace_id, widget_id, entries, by)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(widget_id) and
             widget_id != "" and is_map(entries) and is_binary(by) and by != "" do
    with {:ok, validated} <- validate_record_entries(entries) do
      now = now_ms()
      actor = String.slice(String.trim(by), 0, 128)
      {cleared, saved} = Enum.split_with(validated, fn {_key, value} -> is_nil(value) end)
      cleared_keys = Enum.map(cleared, fn {key, _value} -> key end)

      result =
        Repo.transaction(fn ->
          HomeSpaces.lock_workspace!(workspace_id, now)

          widget =
            Repo.one(
              from(w in Row,
                where:
                  w.workspace_id == ^workspace_id and w.id == ^widget_id and
                    is_nil(w.archived_at),
                limit: 1
              )
            )

          if is_nil(widget) do
            Repo.rollback(:not_found)
          end

          if cleared_keys != [] do
            Repo.delete_all(
              from(r in RecordRow,
                where:
                  r.workspace_id == ^workspace_id and r.widget_id == ^widget_id and
                    r.key in ^cleared_keys
              )
            )
          end

          existing_keys =
            from(r in RecordRow,
              where: r.workspace_id == ^workspace_id and r.widget_id == ^widget_id,
              select: r.key
            )
            |> Repo.all()
            |> MapSet.new()

          new_key_count =
            Enum.count(saved, fn {key, _value} -> not MapSet.member?(existing_keys, key) end)

          if MapSet.size(existing_keys) + new_key_count > @max_records_per_widget do
            Repo.rollback(:record_limit_reached)
          end

          Enum.each(saved, fn {key, value} ->
            row = %RecordRow{
              widget_id: widget_id,
              key: key,
              workspace_id: workspace_id,
              value: value,
              updated_at: now,
              by: actor
            }

            on_conflict_query =
              from(r in RecordRow,
                where: r.workspace_id == fragment("EXCLUDED.workspace_id"),
                update: [set: [value: ^value, updated_at: ^now, by: ^actor]]
              )

            Repo.insert!(row,
              on_conflict: on_conflict_query,
              conflict_target: [:widget_id, :key]
            )
          end)

          merged_state =
            (widget.state_json || %{})
            |> Map.drop(cleared_keys)
            |> Map.merge(Map.new(saved))

          state_to_save =
            if byte_size(Jason.encode!(merged_state)) <= @max_state_bytes,
              do: merged_state,
              else: widget.state_json || %{}

          rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)

          {_count, [updated_widget]} =
            Repo.update_all(
              from(w in Row,
                where: w.workspace_id == ^workspace_id and w.id == ^widget_id,
                select: w
              ),
              set: [state_json: state_to_save, revision: rev, updated_at: now]
            )

          all_records = list_records_raw(workspace_id, widget_id)
          {updated_widget, all_records}
        end)

      case result do
        {:ok, {widget_row, all_records}} ->
          widget_map =
            widget_row
            |> to_map()
            |> Map.put("records", all_records)
            |> attach_source_status(workspace_id)

          HomeEvents.broadcast(workspace_id, "widget.state_updated", %{
            "widget" => widget_map,
            "widget_id" => widget_id,
            "space_id" => widget_map["space_id"],
            "records" => all_records,
            "revision" => widget_map["revision"]
          })

          {:ok, %{widget: widget_map, records: all_records}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def upsert_records(_workspace_id, _widget_id, _entries, _by), do: {:error, :invalid_arguments}

  @doc "Lists persistent interaction records for `widget_id` scoped to `workspace_id`."
  @spec list_records(String.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def list_records(workspace_id, widget_id)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(widget_id) and
             widget_id != "" do
    {:ok, list_records_raw(workspace_id, widget_id)}
  rescue
    _ -> {:error, :unavailable}
  end

  def list_records(_workspace_id, _widget_id), do: {:error, :invalid_arguments}

  @doc "Soft-archives one active Widget scoped to `workspace_id`."
  @spec delete(String.t(), String.t()) :: :ok | {:error, term()}
  def delete(workspace_id, widget_id) do
    case delete_with_meta(workspace_id, widget_id) do
      {:ok, _meta} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Soft-archives one active Widget scoped to `workspace_id` and returns deletion
  metadata with revision.

  In the same Postgres transaction (under `HomeSpaces.lock_workspace!/2`):
  - Counts remaining active (`archived_at IS NULL`) widgets in `workspace_id`
    bound to the archived widget's `loop_id` / `schedule_id`.
  - When `active_refs == 0` and the source is widget-owned (`owned_by_widget_id != nil`
    in `workspace_id`), atomically pauses the Loop
    (`status = "paused"`, `paused_by = "widget_archived"`, `config["pause_reason"]`,
    `config["paused_at"]`) and/or Schedule (`status = "paused"`,
    `attrs["paused_by"] = "widget_archived"`, `attrs["paused_by_widget_id"]`,
    `attrs["paused_at"]`).
  - After transaction commit, invokes `:home_widget_source_lifecycle_mod` to release
    any paused Loop's live spinfoam actor immediately.
  - When the source is shared (`owned_by_widget_id` nil) or
    still referenced by another active widget, leaves the source active and reports
    `shared_loop_still_active` / `shared_schedule_still_active`.
  """
  @spec delete_with_meta(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def delete_with_meta(workspace_id, widget_id)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(widget_id) and
             widget_id != "" do
    now = now_ms()

    result =
      Repo.transaction(fn ->
        HomeSpaces.lock_workspace!(workspace_id, now)

        case Repo.one(
               from(w in Row,
                 where:
                   w.workspace_id == ^workspace_id and w.id == ^widget_id and
                     is_nil(w.archived_at),
                 limit: 1
               )
             ) do
          nil ->
            Repo.rollback(:not_found)

          %Row{} = widget ->
            rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)

            Repo.update_all(
              from(w in Row,
                where:
                  w.workspace_id == ^workspace_id and w.id == ^widget_id and
                    is_nil(w.archived_at)
              ),
              set: [archived_at: now, phase: "archived", revision: rev, updated_at: now]
            )

            if is_binary(widget.seed_key) and widget.seed_key != "" do
              Repo.query!(
                """
                UPDATE home_spaces
                SET dismissed_seed_keys = CASE
                      WHEN NOT ($1 = ANY(dismissed_seed_keys))
                        THEN array_append(dismissed_seed_keys, $1)
                      ELSE dismissed_seed_keys
                    END,
                    updated_at = $2
                WHERE workspace_id = $3
                  AND is_default = true
                  AND archived_at IS NULL
                """,
                [widget.seed_key, now, workspace_id]
              )
            end

            detach_res =
              detach_sources_in_tx!(
                workspace_id,
                widget_id,
                widget.loop_id,
                widget.schedule_id,
                now
              )

            {widget.space_id, rev, widget.loop_id, widget.schedule_id, detach_res.loop,
             detach_res.schedule}
        end
      end)

    case result do
      {:ok, {space_id, rev, loop_id, schedule_id, loop_outcome, schedule_outcome}} ->
        HomeEvents.broadcast(workspace_id, "widget.deleted", %{
          "widget_id" => widget_id,
          "space_id" => space_id,
          "revision" => rev
        })

        case loop_outcome.release do
          {agent_id, paused_loop_id} -> notify_source_release(agent_id, paused_loop_id)
          nil -> :ok
        end

        meta =
          %{
            "deleted" => true,
            "widget_id" => widget_id,
            "space_id" => space_id,
            "revision" => rev
          }
          |> maybe_put("loop_id", loop_id)
          |> maybe_put("schedule_id", schedule_id)
          |> maybe_put("paused_loop_id", loop_outcome.paused_id)
          |> maybe_put("paused_schedule_id", schedule_outcome.paused_id)
          |> then(fn m ->
            if loop_outcome.shared_still_active,
              do: Map.put(m, "shared_loop_still_active", true),
              else: m
          end)
          |> then(fn m ->
            if schedule_outcome.shared_still_active,
              do: Map.put(m, "shared_schedule_still_active", true),
              else: m
          end)

        {:ok, meta}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def delete_with_meta(_workspace_id, _widget_id), do: {:error, :not_found}

  @doc "Counts active (`archived_at IS NULL`) widgets in `workspace_id` bound to `loop_id`."
  @spec active_loop_ref_count(String.t(), String.t()) :: non_neg_integer()
  def active_loop_ref_count(workspace_id, loop_id)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(loop_id) and
             loop_id != "" do
    from(w in Row,
      where: w.workspace_id == ^workspace_id and w.loop_id == ^loop_id and is_nil(w.archived_at),
      select: count(w.id)
    )
    |> Repo.one()
    |> Kernel.||(0)
  rescue
    _ -> 1
  end

  def active_loop_ref_count(_workspace_id, _loop_id), do: 0

  @doc """
  Counts active (`archived_at IS NULL`) widgets bound to `schedule_id`,
  scoped to `workspace_id` when given. Fails safe (`1`) on store error so a
  reaper never deletes an in-use Schedule.
  """
  @spec active_schedule_ref_count(String.t() | nil, String.t()) :: non_neg_integer()
  def active_schedule_ref_count(workspace_id, schedule_id)
      when is_binary(schedule_id) and schedule_id != "" do
    query =
      if is_binary(workspace_id) and workspace_id != "" do
        from(w in Row,
          where:
            w.workspace_id == ^workspace_id and w.schedule_id == ^schedule_id and
              is_nil(w.archived_at),
          select: count(w.id)
        )
      else
        from(w in Row,
          where: w.schedule_id == ^schedule_id and is_nil(w.archived_at),
          select: count(w.id)
        )
      end

    Repo.one(query) || 0
  rescue
    _ -> 1
  end

  def active_schedule_ref_count(_workspace_id, _schedule_id), do: 0

  @doc """
  Reads the `state_json` and persistent `records` of an active Widget strictly
  bound to `(workspace_id, loop_id)`. When `widget_id` is provided, rejects any
  widget not bound to this exact `(workspace_id, loop_id)` with `{:error, :not_found}`.
  """
  @spec read_state_for_loop(String.t(), String.t(), String.t() | nil) ::
          {:ok, widget_record() | nil} | {:error, term()}
  def read_state_for_loop(workspace_id, loop_id, widget_id \\ nil)

  def read_state_for_loop(workspace_id, loop_id, widget_id)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(loop_id) and
             loop_id != "" do
    base =
      from(w in Row,
        where:
          w.workspace_id == ^workspace_id and w.loop_id == ^loop_id and is_nil(w.archived_at),
        order_by: [asc: w.created_at, asc: w.id],
        limit: 1
      )

    query =
      if is_binary(widget_id) and widget_id != "" do
        from(w in base, where: w.id == ^widget_id)
      else
        base
      end

    case Repo.one(query) do
      nil ->
        if is_binary(widget_id) and widget_id != "",
          do: {:error, :not_found},
          else: {:ok, nil}

      %Row{} = row ->
        records = list_records_raw(workspace_id, row.id)

        {:ok,
         row
         |> to_map()
         |> Map.put("records", records)
         |> attach_source_status(workspace_id)}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def read_state_for_loop(_workspace_id, _loop_id, _widget_id), do: {:error, :not_found}

  @doc """
  Idempotently seeds one or more Widgets into the workspace's default HomeSpace
  in a single workspace-locked transaction using `ON CONFLICT DO NOTHING` on
  `(workspace_id, seed_key) WHERE archived_at IS NULL AND seed_key IS NOT NULL`.

  Invariants:
  - Workspace-wide deduplication: moving a seeded widget to another Space never
    causes duplicate seeding or `23505` collisions when deleting Spaces.
  - Never resurrects any `seed_key` present in the default Space's `dismissed_seed_keys`
    (or any dismissed `builtin_type` for builtin specs).
  - Appends newly seeded widgets to the end of the default Space (`sort_order = max + 1`, `col = 0`)
    without altering any existing widget's placement.
  - Only bumps `home_workspace_revisions.revision` when at least one row is actually inserted.
  - When `only_if_empty?: true`, skips seeding if `defaults_seeded_at` is already set,
    `dismissed_seed_keys` is non-empty, or any non-builtin widget row exists in history,
    and stamps `home_workspace_revisions.defaults_seeded_at` so subsequent reads
    short-circuit in O(1) with zero locks or writes.
  - When `only_if_onboarding_home?: true`, skips seeding if any non-builtin widget row
    in workspace history is user-created (`seed_key == nil`), edited (`view_rev > 1`),
    or bound to a Loop/Schedule (`loop_id != nil` or `schedule_id != nil`).
  """
  @spec seed_widgets(String.t(), [map()], keyword()) ::
          {:ok, [widget_record()]} | {:error, term()}
  def seed_widgets(workspace_id, specs, opts \\ [])

  def seed_widgets(workspace_id, [], _opts)
      when is_binary(workspace_id) and workspace_id != "",
      do: {:ok, []}

  def seed_widgets(workspace_id, specs, opts)
      when is_binary(workspace_id) and workspace_id != "" and is_list(specs) and is_list(opts) do
    only_if_empty? = Keyword.get(opts, :only_if_empty?, false)
    only_if_onboarding_home? = Keyword.get(opts, :only_if_onboarding_home?, false)
    mark_defaults_seeded? = Keyword.get(opts, :mark_defaults_seeded?, only_if_empty?)

    with {:ok, validated_specs} <- validate_seed_specs(specs) do
      if validated_specs == [] do
        {:ok, []}
      else
        now = now_ms()

        result =
          Repo.transaction(fn ->
            HomeSpaces.lock_workspace!(workspace_id, now)
            default_space = ensure_default_space_row_in_tx!(workspace_id, now)

            already_defaults_seeded? =
              if only_if_empty? or mark_defaults_seeded? do
                defaults_seeded_in_tx?(workspace_id)
              else
                false
              end

            dismissed_seed_keys = MapSet.new(default_space.dismissed_seed_keys || [])

            dismissed_builtin_types =
              if Enum.any?(validated_specs, &(&1.kind == "builtin")) do
                from(w in Row,
                  where:
                    w.workspace_id == ^workspace_id and w.kind == "builtin" and
                      not is_nil(w.archived_at) and not is_nil(w.builtin_type),
                  select: w.builtin_type,
                  distinct: true
                )
                |> Repo.all()
                |> MapSet.new()
              else
                MapSet.new()
              end

            skip_for_non_empty? =
              cond do
                only_if_empty? ->
                  already_defaults_seeded? or
                    MapSet.size(dismissed_seed_keys) > 0 or
                    from(w in Row,
                      where: w.workspace_id == ^workspace_id and w.kind != "builtin",
                      limit: 1
                    )
                    |> Repo.exists?()

                only_if_onboarding_home? ->
                  (mark_defaults_seeded? and
                     (already_defaults_seeded? or MapSet.size(dismissed_seed_keys) > 0)) or
                    from(w in Row,
                      where:
                        w.workspace_id == ^workspace_id and
                          w.kind != "builtin" and
                          (is_nil(w.seed_key) or
                             not is_nil(w.loop_id) or
                             not is_nil(w.schedule_id) or
                             (w.view_rev > 1 and
                                not (w.seed_key in ^@ephemeral_seed_keys and
                                       is_nil(w.ui_ref) and
                                       fragment(
                                         "COALESCE(?->>'_ephemeral_view_rev', '') = CAST(? AS text)",
                                         w.state_json,
                                         w.view_rev
                                       )))),
                      limit: 1
                    )
                    |> Repo.exists?()

                true ->
                  false
              end

            if skip_for_non_empty? do
              if mark_defaults_seeded? and not already_defaults_seeded? do
                stamp_defaults_seeded_in_tx!(workspace_id, now)
              end

              {:noop, []}
            else
              # Workspace-wide active rows for deduplication; default_space rows for capacity & append order.
              workspace_active_rows =
                from(w in Row,
                  where: w.workspace_id == ^workspace_id and is_nil(w.archived_at),
                  select: {w.space_id, w.seed_key, w.builtin_type, w.sort_order, w.phase}
                )
                |> Repo.all()

              active_seed_keys =
                workspace_active_rows
                |> Enum.map(&elem(&1, 1))
                |> Enum.reject(&is_nil/1)
                |> MapSet.new()

              active_builtin_types =
                workspace_active_rows
                |> Enum.filter(&(elem(&1, 4) != "archived"))
                |> Enum.map(&elem(&1, 2))
                |> Enum.reject(&is_nil/1)
                |> MapSet.new()

              default_space_rows =
                Enum.filter(workspace_active_rows, &(elem(&1, 0) == default_space.id))

              active_count = Enum.count(default_space_rows, &(elem(&1, 4) != "archived"))
              remaining_capacity = max(0, @max_widgets_per_space - active_count)

              to_insert =
                validated_specs
                |> Enum.reject(fn spec ->
                  MapSet.member?(dismissed_seed_keys, spec.seed_key) or
                    MapSet.member?(active_seed_keys, spec.seed_key) or
                    (spec.kind == "builtin" and is_binary(spec.builtin_type) and
                       (MapSet.member?(dismissed_builtin_types, spec.builtin_type) or
                          MapSet.member?(active_builtin_types, spec.builtin_type)))
                end)
                |> Enum.take(remaining_capacity)

              if to_insert == [] do
                if mark_defaults_seeded? and not already_defaults_seeded? do
                  stamp_defaults_seeded_in_tx!(workspace_id, now)
                end

                {:noop, []}
              else
                base_order =
                  if default_space_rows == [],
                    do: 0,
                    else: (default_space_rows |> Enum.map(&elem(&1, 3)) |> Enum.max()) + 1

                entries =
                  to_insert
                  |> Enum.with_index()
                  |> Enum.map(fn {spec, idx} ->
                    seed_entry(workspace_id, default_space.id, spec, base_order + idx, 0, now)
                  end)

                {_count, inserted_rows} =
                  Repo.insert_all(
                    Row,
                    entries,
                    on_conflict: :nothing,
                    conflict_target:
                      {:unsafe_fragment,
                       "(workspace_id, seed_key) WHERE archived_at IS NULL AND seed_key IS NOT NULL"},
                    returning: true
                  )

                if mark_defaults_seeded? do
                  stamp_defaults_seeded_in_tx!(workspace_id, now)
                end

                case inserted_rows do
                  [] ->
                    {:noop, []}

                  rows ->
                    rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)
                    ids = Enum.map(rows, & &1.id)

                    {_updated_count, stamped_rows} =
                      Repo.update_all(
                        from(w in Row,
                          where: w.workspace_id == ^workspace_id and w.id in ^ids,
                          select: w
                        ),
                        set: [revision: rev]
                      )

                    {:inserted, stamped_rows}
                end
              end
            end
          end)

        case result do
          {:ok, {:noop, []}} ->
            {:ok, []}

          {:ok, {:inserted, rows}} ->
            widgets =
              workspace_id
              |> rows_to_maps(rows)
              |> Enum.map(fn widget ->
                record = Map.put(widget, "records", [])

                HomeEvents.broadcast(workspace_id, "widget.created", %{
                  "widget" => record,
                  "widget_id" => record["id"],
                  "space_id" => record["space_id"],
                  "revision" => record["revision"]
                })

                record
              end)

            {:ok, widgets}

          {:error, reason} ->
            {:error, reason}
        end
      end
    end
  rescue
    e ->
      Logger.error("HomeWidgets.seed_widgets failed: #{inspect(e.__struct__)}")
      {:error, :unavailable}
  end

  def seed_widgets(_workspace_id, _specs, _opts), do: {:error, :invalid_arguments}

  defp seed_entry(workspace_id, space_id, spec, order, revision, now) do
    %{
      id: new_widget_id(),
      workspace_id: workspace_id,
      space_id: space_id,
      kind: spec.kind,
      size: spec.size,
      sort_order: order,
      col: 0,
      title: spec.title,
      icon: spec.icon,
      phase: "pinned",
      placement_owner: "agent",
      ui_ref: nil,
      ui_payload: spec.ui_payload,
      view_rev: 1,
      loop_id: nil,
      schedule_id: nil,
      source_conversation_id: nil,
      source_message_id: nil,
      builtin_type: spec.builtin_type,
      seed_key: spec.seed_key,
      state_json: spec.state_json,
      revision: revision,
      archived_at: nil,
      created_at: now,
      updated_at: now
    }
  end

  @doc """
  Creates a Space and places selected starter cards under the same workspace lock.
  Only a fresh Space can receive cards. Retries return the current layout without writing.
  """
  def create_onboarding_space(workspace_id, attrs, first?, specs, connected_keys) do
    with {:ok, seeds} <- validate_seed_specs(specs) do
      now = now_ms()

      result =
        Repo.transaction(fn ->
          HomeSpaces.lock_workspace!(workspace_id, now)

          {status, space, outcomes} =
            case HomeSpaces.create_onboarding_in_tx!(workspace_id, attrs, first?, now) do
              {:created, space, default} ->
                {:created, space, place_starters!(space, default, seeds, connected_keys, now)}

              {status, space} ->
                {status, space, nil}
            end

          layout =
            case get_layout(workspace_id) do
              {:ok, layout} -> layout
              {:error, reason} -> Repo.rollback(reason)
            end

          {status,
           %{
             "space" => HomeSpaces.to_map(space),
             "layout" => layout,
             "already_exists" => status == :already_exists,
             "widget_outcomes" => outcomes || current_outcomes(seeds, space, layout)
           }}
        end)

      case result do
        {:ok, {:created, body}} -> broadcast_creation(workspace_id, body)
        _ -> :ok
      end

      result
    end
  rescue
    error ->
      Logger.error("HomeWidgets.create_onboarding_space failed: #{inspect(error.__struct__)}")
      {:error, :unavailable}
  end

  defp current_outcomes(seeds, space, layout) do
    widgets = Map.new(layout["widgets"], &{&1["seed_key"], &1})

    Enum.map(seeds, fn %{seed_key: key} ->
      row = widgets[key]

      cond do
        key in layout["dismissed_seed_keys"] or
            (not is_nil(row) and row["phase"] in ["archived", "done"]) ->
          outcome(key, "dismissed")

        row && row["space_id"] == space.id ->
          outcome(key, "present", row["id"])

        row ->
          outcome(key, "elsewhere", row["id"])

        true ->
          outcome(key, "not_placed")
      end
    end)
  end

  defp place_starters!(_space, _default, [], _connected_keys, _now), do: []

  defp place_starters!(space, default, seeds, connected_keys, now) do
    keys = Enum.map(seeds, & &1.seed_key)

    active =
      from(w in Row,
        where:
          w.workspace_id == ^space.workspace_id and
            is_nil(w.archived_at) and w.seed_key in ^keys
      )
      |> Repo.all()
      |> Map.new(&{&1.seed_key, &1})

    dismissed = default.dismissed_seed_keys || []

    ids = Enum.map(active, fn {_, row} -> row.id end)

    widgets_with_records =
      from(r in RecordRow,
        where: r.workspace_id == ^space.workspace_id and r.widget_id in ^ids,
        distinct: true,
        select: r.widget_id
      )
      |> Repo.all()
      |> MapSet.new()

    {results, _count} =
      Enum.map_reduce(seeds, 0, fn spec, order ->
        key = spec.seed_key
        row = active[key]

        cond do
          key in dismissed or (not is_nil(row) and row.phase in ["archived", "done"]) ->
            {outcome(key, "dismissed"), order}

          row && row.space_id != default.id ->
            {outcome(key, "moved_elsewhere", row.id), order}

          row &&
              (MapSet.member?(widgets_with_records, row.id) or not untouched_starter?(row, spec)) ->
            {outcome(key, "edited", row.id), order}

          is_nil(row) and not connected?(connected_keys, key) ->
            {outcome(key, "not_connected"), order}

          order >= @max_widgets_per_space ->
            Repo.rollback(:widget_limit_reached)

          row ->
            query =
              from(w in Row,
                where:
                  w.workspace_id == ^space.workspace_id and
                    w.id == ^row.id and w.revision == ^row.revision and is_nil(w.archived_at)
              )

            case Repo.update_all(query,
                   set: [
                     space_id: space.id,
                     sort_order: order,
                     col: 0,
                     revision: space.revision,
                     updated_at: now
                   ]
                 ) do
              {1, _} -> :ok
              {0, _} -> Repo.rollback(:conflict)
            end

            {outcome(key, "moved", row.id), order + 1}

          true ->
            entry = seed_entry(space.workspace_id, space.id, spec, order, space.revision, now)
            {1, _} = Repo.insert_all(Row, [entry])
            {outcome(key, "created", entry.id), order + 1}
        end
      end)

    results
  end

  defp connected?({:ok, keys}, key), do: MapSet.member?(keys, key)
  defp connected?({:error, _}, _key), do: Repo.rollback(:unavailable)

  # Inserting another widget can shift this one and change updated_at without a user edit.
  defp untouched_starter?(row, spec) do
    row.kind == "custom_ui" and row.phase == "pinned" and row.placement_owner == "agent" and
      row.view_rev == 1 and is_nil(row.ui_ref) and is_nil(row.loop_id) and
      is_nil(row.schedule_id) and
      row.title == get_in(row.ui_payload, ["view", "title"]) and row.icon == spec.icon and
      row.size == spec.size and row.state_json == spec.state_json and row.col == 0
  end

  defp outcome(key, status), do: %{"seed_key" => key, "status" => status, "reason" => status}
  defp outcome(key, status, id), do: %{"seed_key" => key, "status" => status, "widget_id" => id}

  defp broadcast_creation(workspace_id, body) do
    space = body["space"]

    HomeEvents.broadcast(workspace_id, "space.created", %{
      "space" => space,
      "space_id" => space["id"],
      "revision" => space["revision"]
    })

    widgets = Map.new(body["layout"]["widgets"], &{&1["id"], &1})

    for %{"widget_id" => id, "status" => status} when status in ["moved", "created"] <-
          body["widget_outcomes"] do
      type = if status == "moved", do: "widget.updated", else: "widget.created"

      HomeEvents.broadcast(workspace_id, type, %{
        "widget" => Map.fetch!(widgets, id),
        "widget_id" => id,
        "space_id" => space["id"],
        "revision" => space["revision"]
      })
    end
  end

  @doc """
  Stamps `home_workspace_revisions.defaults_seeded_at` once so subsequent
  `GET /home/layout` calls short-circuit onboarding checks in O(1) with zero locks.
  """
  @spec mark_defaults_seeded(String.t()) :: :ok | {:error, term()}
  def mark_defaults_seeded(workspace_id)
      when is_binary(workspace_id) and workspace_id != "" do
    now = now_ms()

    Repo.query!(
      """
      INSERT INTO home_workspace_revisions (workspace_id, revision, defaults_seeded_at, updated_at)
      VALUES ($1, 0, $2, $2)
      ON CONFLICT (workspace_id)
      DO UPDATE SET defaults_seeded_at = COALESCE(home_workspace_revisions.defaults_seeded_at, EXCLUDED.defaults_seeded_at)
      """,
      [workspace_id, now]
    )

    :ok
  rescue
    _ -> {:error, :unavailable}
  end

  def mark_defaults_seeded(_), do: {:error, :invalid_arguments}

  @doc """
  Archives unedited seeded widgets (`view_rev == 1`, `loop_id == nil`, `schedule_id == nil`,
  `kind != "builtin"`) matching `seed_keys` when their backing plugin is uninstalled.
  Does NOT record `seed_keys` in `dismissed_seed_keys` so re-installing the plugin can
  cleanly seed them again. Widgets already refreshed or edited (`view_rev > 1`) are kept.
  """
  @spec archive_unedited_seeded_widgets(String.t(), [String.t()]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def archive_unedited_seeded_widgets(workspace_id, []),
    do:
      if(is_binary(workspace_id) and workspace_id != "",
        do: {:ok, 0},
        else: {:error, :invalid_arguments}
      )

  def archive_unedited_seeded_widgets(workspace_id, seed_keys)
      when is_binary(workspace_id) and workspace_id != "" and is_list(seed_keys) do
    keys = Enum.filter(seed_keys, &(is_binary(&1) and &1 != ""))

    if keys == [] do
      {:ok, 0}
    else
      now = now_ms()

      result =
        Repo.transaction(fn ->
          HomeSpaces.lock_workspace!(workspace_id, now)

          targets =
            from(w in Row,
              where:
                w.workspace_id == ^workspace_id and
                  w.seed_key in ^keys and
                  w.kind != "builtin" and
                  w.view_rev == 1 and
                  is_nil(w.loop_id) and
                  is_nil(w.schedule_id) and
                  is_nil(w.archived_at),
              select: {w.id, w.space_id}
            )
            |> Repo.all()

          case targets do
            [] ->
              {:noop, []}

            rows ->
              rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)
              ids = Enum.map(rows, &elem(&1, 0))

              Repo.update_all(
                from(w in Row,
                  where:
                    w.workspace_id == ^workspace_id and w.id in ^ids and is_nil(w.archived_at)
                ),
                set: [archived_at: now, phase: "archived", revision: rev, updated_at: now]
              )

              {:archived, rev, rows}
          end
        end)

      case result do
        {:ok, {:noop, []}} ->
          {:ok, 0}

        {:ok, {:archived, rev, rows}} ->
          Enum.each(rows, fn {widget_id, space_id} ->
            HomeEvents.broadcast(workspace_id, "widget.deleted", %{
              "widget_id" => widget_id,
              "space_id" => space_id,
              "revision" => rev
            })
          end)

          {:ok, length(rows)}

        {:error, reason} ->
          {:error, reason}
      end
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def archive_unedited_seeded_widgets(_workspace_id, _seed_keys), do: {:error, :invalid_arguments}

  @doc """
  Fetches the active (non-archived) HomeWidget matching `(workspace_id, seed_key)`
  using the partial unique index `(workspace_id, seed_key) WHERE archived_at IS NULL`.
  """
  @spec get_active_by_seed_key(String.t(), String.t()) ::
          {:ok, widget_record()} | :not_found | {:error, term()}
  def get_active_by_seed_key(workspace_id, seed_key)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(seed_key) and
             seed_key != "" do
    case Repo.one(
           from(w in Row,
             where:
               w.workspace_id == ^workspace_id and w.seed_key == ^seed_key and
                 is_nil(w.archived_at) and w.phase != "archived",
             limit: 1
           )
         ) do
      %Row{} = row ->
        records = list_records_raw(workspace_id, row.id)

        {:ok,
         row
         |> to_map()
         |> Map.put("records", records)
         |> attach_source_status(workspace_id)}

      nil ->
        :not_found
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def get_active_by_seed_key(_workspace_id, _seed_key), do: :not_found

  defp defaults_seeded_in_tx?(workspace_id) do
    case Repo.query!(
           "SELECT defaults_seeded_at FROM home_workspace_revisions WHERE workspace_id = $1",
           [workspace_id]
         ).rows do
      [[ts]] when is_integer(ts) -> true
      _ -> false
    end
  end

  defp stamp_defaults_seeded_in_tx!(workspace_id, now) do
    Repo.query!(
      """
      UPDATE home_workspace_revisions
      SET defaults_seeded_at = COALESCE(defaults_seeded_at, $2)
      WHERE workspace_id = $1
      """,
      [workspace_id, now]
    )
  end

  defp ensure_default_space_row_in_tx!(workspace_id, now) do
    case fetch_default_space_row(workspace_id) do
      %HomeSpaces.Row{} = space ->
        space

      nil ->
        HomeSpaces.ensure_default_space_in_tx!(workspace_id, now)
        fetch_default_space_row(workspace_id) || Repo.rollback(:space_not_found)
    end
  end

  defp fetch_default_space_row(workspace_id) do
    Repo.one(
      from(s in HomeSpaces.Row,
        where: s.workspace_id == ^workspace_id and s.is_default == true and is_nil(s.archived_at),
        limit: 1
      )
    )
  end

  defp validate_seed_specs(specs) do
    Enum.reduce_while(specs, {:ok, {[], MapSet.new()}}, fn
      spec, {:ok, {acc, seen}} when is_map(spec) ->
        with {:ok, seed_key} <- validate_required_id(attr(spec, "seed_key"), "seed_key"),
             {:ok, kind} <- validate_kind(attr(spec, "kind") || "custom_ui"),
             {:ok, size} <- validate_size(attr(spec, "size") || "small"),
             {:ok, icon} <- validate_optional_icon(attr(spec, "icon")),
             {:ok, builtin_type} <-
               validate_optional_id(attr(spec, "builtin_type"), "builtin_type"),
             {:ok, state_json} <- validate_state_json(attr(spec, "state_json") || %{}),
             {:ok, ui_payload} <-
               if(is_nil(attr(spec, "ui_payload")),
                 do: {:ok, nil},
                 else: validate_ui_payload_map(attr(spec, "ui_payload"))
               ),
             {:ok, title} <-
               resolve_title(attr(spec, "title"), ui_payload, kind, builtin_type) do
          if MapSet.member?(seen, seed_key) do
            {:cont, {:ok, {acc, seen}}}
          else
            validated = %{
              seed_key: seed_key,
              kind: kind,
              size: size,
              title: title,
              icon: icon,
              builtin_type: builtin_type,
              ui_payload: ui_payload,
              state_json: state_json
            }

            {:cont, {:ok, {[validated | acc], MapSet.put(seen, seed_key)}}}
          end
        else
          error -> {:halt, error}
        end

      _, _ ->
        {:halt, {:error, :invalid_arguments}}
    end)
    |> case do
      {:ok, {list, _seen}} -> {:ok, Enum.reverse(list)}
      error -> error
    end
  end

  @doc """
  Atomically updates `space_id`, `sort_order`, optional `col`, and optional `size`
  for a batch of Widgets in `workspace_id`. Enforces space ownership and per-space
  capacity limits. Does not bump `view_rev` (Placement is independent of content).
  """
  @spec reorder(String.t(), [map()]) :: {:ok, [widget_record()]} | {:error, term()}
  def reorder(workspace_id, items)
      when is_binary(workspace_id) and workspace_id != "" and is_list(items) do
    with {:ok, normalized} <- validate_reorder_items(items) do
      if normalized == [] do
        {:ok, []}
      else
        now = now_ms()

        result =
          Repo.transaction(fn ->
            HomeSpaces.lock_workspace!(workspace_id, now)

            target_space_ids =
              normalized
              |> Enum.map(& &1.space_id)
              |> Enum.uniq()

            valid_spaces =
              from(s in HomeSpaces.Row,
                where:
                  s.workspace_id == ^workspace_id and s.id in ^target_space_ids and
                    is_nil(s.archived_at),
                select: s.id
              )
              |> Repo.all()
              |> MapSet.new()

            if MapSet.size(valid_spaces) != length(target_space_ids) do
              Repo.rollback(:space_not_found)
            end

            deduped_items = dedupe_reorder_items(normalized)
            requested_ids = Enum.map(deduped_items, & &1.id)

            existing_rows =
              from(w in Row,
                where:
                  w.workspace_id == ^workspace_id and w.id in ^requested_ids and
                    is_nil(w.archived_at)
              )
              |> Repo.all()

            if existing_rows == [] do
              {:noop, []}
            else
              rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)

              affected_space_ids =
                (Enum.map(existing_rows, & &1.space_id) ++ target_space_ids)
                |> Enum.uniq()

              affected_rows =
                from(w in Row,
                  where:
                    w.workspace_id == ^workspace_id and w.space_id in ^affected_space_ids and
                      is_nil(w.archived_at)
                )
                |> Repo.all()

              writes = plan_collision_free_reorder(affected_rows, deduped_items)

              # Phase 1 (Park): move all affected/updated rows to distinct negative temporary
              # sort_order slots so swaps, cycles, and cross-space insertions never trip
              # unique (space_id, sort_order, col) constraints.
              writes
              |> Enum.with_index(1)
              |> Enum.each(fn {entry, idx} ->
                Repo.update_all(
                  from(w in Row,
                    where:
                      w.workspace_id == ^workspace_id and w.id == ^entry.id and
                        is_nil(w.archived_at)
                  ),
                  set: [sort_order: -(1_000_000 + idx)]
                )
              end)

              # Phase 2 (Place): write final collision-free positions atomically.
              updated_rows =
                Enum.reduce(writes, [], fn entry, acc ->
                  {_count, rows} =
                    Repo.update_all(
                      from(w in Row,
                        where:
                          w.workspace_id == ^workspace_id and w.id == ^entry.id and
                            is_nil(w.archived_at),
                        select: w
                      ),
                      set: [
                        space_id: entry.space_id,
                        sort_order: entry.sort_order,
                        col: entry.col,
                        size: entry.size,
                        revision: rev,
                        updated_at: now
                      ]
                    )

                  rows ++ acc
                end)

              overflow? =
                from(w in Row,
                  where:
                    w.workspace_id == ^workspace_id and w.space_id in ^target_space_ids and
                      is_nil(w.archived_at) and w.phase != "archived",
                  group_by: w.space_id,
                  having: count(w.id) > ^@max_widgets_per_space,
                  select: w.space_id,
                  limit: 1
                )
                |> Repo.exists?()

              if overflow? do
                Repo.rollback(:widget_limit_reached)
              end

              {:updated, rev, Enum.reverse(updated_rows)}
            end
          end)

        case result do
          {:ok, {:noop, []}} ->
            {:ok, []}

          {:ok, {:updated, rev, rows}} ->
            widgets = rows_to_maps(workspace_id, rows)

            HomeEvents.broadcast(workspace_id, "widgets.reordered", %{
              "widgets" => widgets,
              "revision" => rev
            })

            {:ok, widgets}

          {:error, reason} ->
            {:error, reason}
        end
      end
    end
  rescue
    e ->
      log_reorder_error(e)
      {:error, :unavailable}
  end

  def reorder(_workspace_id, _items), do: {:error, :invalid_arguments}

  defp log_create_error(%Postgrex.Error{postgres: pg}) when is_map(pg) do
    Logger.error(
      "HomeWidgets.create failed: Postgrex.Error code=#{inspect(pg[:code])} constraint=#{inspect(pg[:constraint])}"
    )
  end

  defp log_create_error(e) do
    Logger.error("HomeWidgets.create failed: #{inspect(e.__struct__)}")
  end

  defp find_active_by_business_key(workspace_id, _space_id, "builtin", builtin_type, _loop_id)
       when is_binary(builtin_type) and builtin_type != "" do
    Repo.one(
      from(w in Row,
        where:
          w.workspace_id == ^workspace_id and w.kind == "builtin" and
            w.builtin_type == ^builtin_type and is_nil(w.archived_at) and w.phase != "archived",
        order_by: [asc: w.created_at, asc: w.id],
        limit: 1
      )
    )
  end

  defp find_active_by_business_key(workspace_id, space_id, _kind, _builtin_type, loop_id)
       when is_binary(loop_id) and loop_id != "" do
    Repo.one(
      from(w in Row,
        where:
          w.workspace_id == ^workspace_id and w.space_id == ^space_id and w.loop_id == ^loop_id and
            is_nil(w.archived_at) and w.phase != "archived",
        order_by: [asc: w.created_at, asc: w.id],
        limit: 1
      )
    )
  end

  defp find_active_by_business_key(_workspace_id, _space_id, _kind, _builtin_type, _loop_id),
    do: nil

  defp upsert_existing_business_widget_in_tx!(workspace_id, %Row{} = existing, incoming, now) do
    next_ui_ref = incoming.ui_ref || existing.ui_ref
    next_ui_payload = incoming.ui_payload || existing.ui_payload

    ui_changed? =
      (not is_nil(incoming.ui_ref) and incoming.ui_ref != existing.ui_ref) or
        (not is_nil(incoming.ui_payload) and incoming.ui_payload != existing.ui_payload)

    next_kind =
      promote_bound_kind(
        existing.kind,
        existing.loop_id,
        incoming.schedule_id || existing.schedule_id,
        has_declarative_ui?(next_ui_ref, next_ui_payload)
      )

    next_phase =
      if ui_changed? and existing.phase == "working" and incoming.phase != "working",
        do: incoming.phase,
        else: existing.phase

    conv_changed? =
      is_binary(incoming.source_conversation_id) and incoming.source_conversation_id != "" and
        incoming.source_conversation_id != existing.source_conversation_id

    schedule_changed? =
      not is_nil(incoming.schedule_id) and incoming.schedule_id != existing.schedule_id

    assert_owns? = Map.get(incoming, :assert_owns?, false)

    if ui_changed? or next_kind != existing.kind or conv_changed? or schedule_changed? do
      rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)

      set_fields =
        [
          kind: next_kind,
          phase: next_phase,
          ui_ref: next_ui_ref,
          ui_payload: next_ui_payload,
          revision: rev,
          updated_at: now
        ] ++
          if(ui_changed? and is_binary(incoming.title) and incoming.title != "",
            do: [title: incoming.title],
            else: []
          ) ++
          if(not is_nil(incoming.icon), do: [icon: incoming.icon], else: []) ++
          if(not is_nil(incoming.schedule_id),
            do: [schedule_id: incoming.schedule_id],
            else: []
          ) ++
          if(conv_changed?,
            do: [source_conversation_id: incoming.source_conversation_id],
            else: []
          )

      update_opts =
        if ui_changed?,
          do: [set: set_fields, inc: [view_rev: 1]],
          else: [set: set_fields]

      {_count, [updated]} =
        Repo.update_all(
          from(w in Row,
            where: w.workspace_id == ^workspace_id and w.id == ^existing.id,
            select: w
          ),
          update_opts
        )

      {attach_res, detach_res, updated} =
        if schedule_changed? or assert_owns? do
          final_schedule_id = incoming.schedule_id || existing.schedule_id

          d_schedule_id =
            if schedule_changed? and is_binary(existing.schedule_id),
              do: existing.schedule_id,
              else: nil

          {a_res, d_res} =
            reconcile_sources_in_tx!(
              workspace_id,
              existing.id,
              existing.loop_id,
              final_schedule_id,
              assert_owns?,
              now,
              explicit_loop?: false,
              explicit_schedule?: not is_nil(incoming.schedule_id),
              loop_changed?: false,
              schedule_changed?:
                not is_nil(incoming.schedule_id) and final_schedule_id != existing.schedule_id,
              detach_schedule_id: d_schedule_id
            )

          {a_res, d_res, apply_cleared_sources(updated, a_res)}
        else
          {nil, nil, updated}
        end

      {:updated, updated, attach_res, detach_res}
    else
      {:existing, existing}
    end
  end

  defp evacuate_slot_collision_in_tx!(
         workspace_id,
         other_unarchived_rows,
         space_id,
         target_sort_order,
         target_col,
         target_size,
         rev,
         now
       ) do
    target_cols = if full_width_size?(target_size), do: [0, 1], else: [target_col]

    collision? =
      Enum.any?(other_unarchived_rows, fn row ->
        row_cols = if full_width_size?(row.size), do: [0, 1], else: [row.col || 0]
        row.sort_order == target_sort_order and Enum.any?(row_cols, &(&1 in target_cols))
      end)

    if not collision? do
      []
    else
      virtual_incoming_entries = [
        %{
          row: %{created_at: now},
          id: "__incoming_0__",
          requested?: true,
          input_index: 0,
          space_id: space_id,
          sort_order: target_sort_order,
          col: if(full_width_size?(target_size), do: 0, else: target_col),
          size: target_size
        }
      ]

      virtual_ids = MapSet.new(virtual_incoming_entries, & &1.id)

      resident_entries =
        Enum.map(other_unarchived_rows, fn row ->
          %{
            row: row,
            id: row.id,
            requested?: false,
            input_index: nil,
            space_id: row.space_id,
            sort_order: row.sort_order,
            col: row.col || 0,
            size: row.size
          }
        end)

      shifted_entries =
        (virtual_incoming_entries ++ resident_entries)
        |> resolve_space_slot_collisions()
        |> Enum.reject(&MapSet.member?(virtual_ids, &1.id))
        |> Enum.filter(&(&1.sort_order != &1.row.sort_order))

      if shifted_entries == [] do
        []
      else
        # Phase 1 (Park): move colliding residents to distinct temporary negative slots.
        shifted_entries
        |> Enum.with_index(1)
        |> Enum.each(fn {entry, idx} ->
          Repo.update_all(
            from(w in Row,
              where:
                w.workspace_id == ^workspace_id and w.id == ^entry.id and is_nil(w.archived_at)
            ),
            set: [sort_order: -(1_000_000 + idx)]
          )
        end)

        # Phase 2 (Place): write collision-free shifted positions atomically.
        shifted_entries
        |> Enum.reduce([], fn entry, acc ->
          {_count, rows} =
            Repo.update_all(
              from(w in Row,
                where:
                  w.workspace_id == ^workspace_id and w.id == ^entry.id and is_nil(w.archived_at),
                select: w
              ),
              set: [
                sort_order: entry.sort_order,
                revision: rev,
                updated_at: now
              ]
            )

          rows ++ acc
        end)
        |> Enum.reverse()
      end
    end
  end

  defp log_reorder_error(%Postgrex.Error{postgres: pg}) when is_map(pg) do
    Logger.error(
      "HomeWidgets.reorder failed: Postgrex.Error code=#{inspect(pg[:code])} constraint=#{inspect(pg[:constraint])}"
    )
  end

  defp log_reorder_error(e) do
    Logger.error("HomeWidgets.reorder failed: #{inspect(e.__struct__)}")
  end

  defp dedupe_reorder_items(items) do
    items
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {item, idx}, acc ->
      Map.put(acc, item.id, Map.put(item, :input_index, idx))
    end)
    |> Map.values()
    |> Enum.sort_by(& &1.input_index)
  end

  defp plan_collision_free_reorder(affected_rows, deduped_items) do
    requested_by_id = Map.new(deduped_items, &{&1.id, &1})

    desired_entries =
      Enum.map(affected_rows, fn row ->
        case Map.get(requested_by_id, row.id) do
          nil ->
            %{
              row: row,
              id: row.id,
              requested?: false,
              input_index: nil,
              space_id: row.space_id,
              sort_order: row.sort_order,
              col: row.col || 0,
              size: row.size
            }

          item ->
            %{
              row: row,
              id: row.id,
              requested?: true,
              input_index: item.input_index,
              space_id: item.space_id,
              sort_order: item.sort_order,
              col: if(is_integer(item.col), do: item.col, else: row.col || 0),
              size: item.size || row.size
            }
        end
      end)

    resolved_entries =
      desired_entries
      |> Enum.group_by(& &1.space_id)
      |> Enum.flat_map(fn {_space_id, entries} ->
        resolve_space_slot_collisions(entries)
      end)

    resolved_entries
    |> Enum.filter(fn entry ->
      entry.requested? or
        entry.space_id != entry.row.space_id or
        entry.sort_order != entry.row.sort_order or
        entry.col != (entry.row.col || 0) or
        entry.size != entry.row.size
    end)
    |> Enum.sort_by(fn entry ->
      if entry.requested?,
        do: {0, entry.input_index, entry.id},
        else: {1, entry.sort_order, entry.id}
    end)
  end

  defp resolve_space_slot_collisions(entries) do
    ordered =
      Enum.sort_by(entries, fn entry ->
        {
          entry.sort_order,
          if(entry.requested?, do: 0, else: 1),
          entry.col,
          entry.input_index || 0,
          entry.row.created_at || 0,
          entry.id
        }
      end)

    {resolved, _occupied} =
      Enum.reduce(ordered, {[], MapSet.new()}, fn entry, {acc, occupied} ->
        full_width? = full_width_size?(entry.size)
        col = if full_width?, do: 0, else: entry.col
        cols = if full_width?, do: [0, 1], else: [col]
        final_sort_order = next_free_sort_order(occupied, entry.sort_order, cols)
        updated = %{entry | sort_order: final_sort_order, col: col}
        next_occupied = Enum.reduce(cols, occupied, &MapSet.put(&2, {final_sort_order, &1}))
        {[updated | acc], next_occupied}
      end)

    Enum.reverse(resolved)
  end

  defp next_free_sort_order(occupied, sort_order, cols) when is_list(cols) do
    if Enum.any?(cols, &MapSet.member?(occupied, {sort_order, &1})) do
      next_free_sort_order(occupied, sort_order + 1, cols)
    else
      sort_order
    end
  end

  @doc """
  Atomically refreshes `ui_ref`, `ui_payload`, and `view_rev` in place for all
  active Widgets bound to `loop_id` or `schedule_id` within `workspace_id`,
  preserving all persistent `home_widget_records` and Placement, advancing any
  `phase: "working"` widget to `"pinned"`, and broadcasting `widget.ui_refreshed`
  for each updated widget.

  Options:
  - `register_ui_view: true` — registers `(workspace_id, ui_ref, ui_payload)` into
    `home_ui_views` inside the same Postgres transaction before updating widgets.
  - `data: map` — pure data refresh for CIR v1 widgets (PR 25 Spinfoam eBPF Loop):
    atomically replaces only `ui_payload["data"]` in place, preserves the compiled
    CIR `program` and all `home_widget_records`, and increments `view_rev`.
  """
  @spec refresh_by_source(
          String.t(),
          map(),
          String.t() | nil,
          map() | nil,
          String.t() | nil,
          keyword()
        ) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def refresh_by_source(workspace_id, source, ui_ref, ui_payload \\ nil, title \\ nil, opts \\ [])

  def refresh_by_source(workspace_id, source, ui_ref, nil, title, opts)
      when is_binary(workspace_id) and workspace_id != "" and is_map(source) and
             (is_nil(ui_ref) or ui_ref == "") and is_list(opts) do
    case Keyword.fetch(opts, :data) do
      {:ok, data} when is_map(data) ->
        refresh_cir_data_by_source(workspace_id, source, data, title, opts)

      {:ok, _invalid} ->
        {:error, {:invalid_field, "data", "must be a JSON object"}}

      :error ->
        {:ok, 0}
    end
  end

  def refresh_by_source(workspace_id, source, ui_ref, ui_payload, title, opts)
      when is_binary(workspace_id) and workspace_id != "" and is_map(source) and
             is_binary(ui_ref) and ui_ref != "" and is_list(opts) do
    loop_id = present_string(Map.get(source, :loop_id) || Map.get(source, "loop_id"))
    schedule_id = present_string(Map.get(source, :schedule_id) || Map.get(source, "schedule_id"))
    register_view? = Keyword.get(opts, :register_ui_view, false)

    if is_nil(loop_id) and is_nil(schedule_id) do
      {:ok, 0}
    else
      # Strict match by exact loop_id or schedule_id only (never broad conversation_id
      # matching, which would overwrite unrelated cards in the same Router chat).
      base_query =
        from(w in Row,
          where: w.workspace_id == ^workspace_id and is_nil(w.archived_at),
          select: w
        )

      query =
        cond do
          is_binary(loop_id) and is_binary(schedule_id) ->
            from(w in base_query, where: w.loop_id == ^loop_id or w.schedule_id == ^schedule_id)

          is_binary(loop_id) ->
            from(w in base_query, where: w.loop_id == ^loop_id)

          true ->
            from(w in base_query, where: w.schedule_id == ^schedule_id)
        end

      # Fast read-only partial-index check: zero transaction, zero lock, zero revision bump
      # when no active widget is bound to this loop/schedule.
      if not Repo.exists?(from(w in query, limit: 1)) do
        {:ok, 0}
      else
        with {:ok, validated_ui_ref} <- validate_optional_ui_ref(ui_ref),
             {:ok, normalized_payload} <-
               resolve_ui_payload(workspace_id, validated_ui_ref, ui_payload) do
          now = now_ms()

          case Repo.transaction(fn ->
                 HomeSpaces.lock_workspace!(workspace_id, now)

                 if is_binary(loop_id) and Keyword.has_key?(opts, :expected_loop_incarnation) do
                   expected_sources =
                     opts
                     |> Keyword.get(:expected_loop_sources, [])
                     |> List.wrap()
                     |> Kernel.++(List.wrap(Keyword.get(opts, :expected_loop_source)))
                     |> Enum.filter(&(is_binary(&1) and &1 != ""))
                     |> Enum.uniq()

                   verify_active_loop_incarnation!(
                     workspace_id,
                     loop_id,
                     Keyword.get(opts, :expected_loop_incarnation),
                     expected_sources
                   )
                 end

                 if not Repo.exists?(from(w in query, limit: 1)) do
                   {0, []}
                 else
                   if register_view? do
                     unless is_map(normalized_payload) do
                       Repo.rollback({:invalid_field, "ui_payload", "must be an object"})
                     end

                     insert_ui_view_row!(workspace_id, validated_ui_ref, normalized_payload, now)
                   end

                   rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)

                   loop_conv_id =
                     if is_binary(loop_id) do
                       resolve_loop_conversation_id(workspace_id, loop_id, nil)
                     else
                       nil
                     end

                   set_fields =
                     [
                       ui_ref: validated_ui_ref,
                       ui_payload: normalized_payload,
                       revision: rev,
                       updated_at: now
                     ] ++
                       if(is_binary(loop_conv_id),
                         do: [source_conversation_id: loop_conv_id],
                         else: []
                       ) ++
                       if(is_binary(title) and String.trim(title) != "",
                         do: [title: String.slice(String.trim(title), 0, @max_title_chars)],
                         else: []
                       )

                   update_query =
                     from(w in query,
                       update: [
                         set: [
                           phase:
                             fragment(
                               "CASE WHEN ? = 'working' THEN 'pinned' ELSE ? END",
                               w.phase,
                               w.phase
                             ),
                           kind:
                             fragment(
                               "CASE WHEN ? != 'builtin' THEN 'custom_ui' ELSE ? END",
                               w.kind,
                               w.kind
                             )
                         ]
                       ]
                     )

                   Repo.update_all(
                     update_query,
                     set: set_fields,
                     inc: [view_rev: 1]
                   )
                 end
               end) do
            {:ok, {count, rows}} ->
              records_by_widget =
                case Enum.map(rows, & &1.id) do
                  [] ->
                    %{}

                  widget_ids ->
                    from(r in RecordRow,
                      where: r.workspace_id == ^workspace_id and r.widget_id in ^widget_ids,
                      order_by: [asc: r.key]
                    )
                    |> Repo.all()
                    |> Enum.group_by(& &1.widget_id, &record_to_map/1)
                end

              task_ids_by_loop = loop_task_ids_by_loop_id(workspace_id, rows)

              rows
              |> Enum.map(fn row ->
                row
                |> to_map(Map.get(task_ids_by_loop, row.loop_id))
                |> Map.put("records", Map.get(records_by_widget, row.id, []))
              end)
              |> attach_source_statuses(workspace_id)
              |> Enum.each(fn record ->
                HomeEvents.broadcast(workspace_id, "widget.ui_refreshed", %{
                  "widget" => record,
                  "widget_id" => record["id"],
                  "space_id" => record["space_id"],
                  "ui_ref" => validated_ui_ref,
                  "view_rev" => record["view_rev"],
                  "revision" => record["revision"]
                })
              end)

              {:ok, count}

            {:error, reason} ->
              {:error, reason}
          end
        end
      end
    end
  rescue
    e ->
      Logger.error("HomeWidgets.refresh_by_source failed: #{inspect(e.__struct__)}")
      {:error, :unavailable}
  end

  def refresh_by_source(_workspace_id, _source, _ui_ref, _ui_payload, _title, _opts), do: {:ok, 0}

  # Pure data refresh for CIR v1 widgets: replaces only `ui_payload["data"]` in place,
  # preserving compiled nodes/exprs/handlers, ui_ref, phase, kind, and all home_widget_records.
  defp refresh_cir_data_by_source(workspace_id, source, data, title, opts) do
    loop_id = present_string(Map.get(source, :loop_id) || Map.get(source, "loop_id"))
    schedule_id = present_string(Map.get(source, :schedule_id) || Map.get(source, "schedule_id"))
    expected_incarnation = Keyword.get(opts, :expected_incarnation)

    with {:ok, expected_ui_ref} <- parse_optional_expected_ui_ref_opt(opts) do
      cond do
        is_nil(loop_id) and is_nil(schedule_id) ->
          {:ok, 0}

        SalixStore.IntelligentUI.Compiler.contains_forbidden_key?(data) ->
          {:error, {:invalid_field, "data", "contains forbidden prototype key"}}

        true ->
          case SalixStore.IntelligentUI.Compiler.sanitize_person_srcs(data) do
            {:error, :depth_exceeded} ->
              {:error, {:invalid_field, "data", "exceeds maximum nesting depth"}}

            {:ok, clean_data} ->
              # Stabilize media refs BEFORE opening the Repo.transaction (0 network/S3 I/O under DB lock).
              stabilized_data = SalixStore.IntelligentUI.MediaCAS.stabilize_data_media(clean_data)

              case Jason.encode(stabilized_data) do
                {:ok, encoded} when byte_size(encoded) <= 64 * 1024 ->
                  do_refresh_cir_data_by_source(
                    workspace_id,
                    loop_id,
                    schedule_id,
                    expected_ui_ref,
                    expected_incarnation,
                    stabilized_data,
                    title
                  )

                {:ok, _} ->
                  {:error, {:invalid_field, "data", "exceeds 64 KiB"}}

                {:error, _} ->
                  {:error, {:invalid_field, "data", "must be JSON-encodable"}}
              end
          end
      end
    end
  end

  defp parse_optional_expected_ui_ref_opt(opts) when is_list(opts) do
    case Keyword.fetch(opts, :expected_ui_ref) do
      :error ->
        {:ok, nil}

      {:ok, value} when is_binary(value) ->
        trimmed = String.trim(value)

        if trimmed != "" do
          {:ok, trimmed}
        else
          {:error, {:invalid_field, "expected_ui_ref", "must be a non-empty string"}}
        end

      {:ok, _other} ->
        {:error, {:invalid_field, "expected_ui_ref", "must be a non-empty string"}}
    end
  end

  defp verify_active_loop_incarnation!(
         workspace_id,
         loop_id,
         expected_incarnation,
         expected_loop_sources \\ []
       ) do
    if not is_integer(expected_incarnation) do
      Repo.rollback(:stale_incarnation)
    end

    sources =
      expected_loop_sources
      |> List.wrap()
      |> Enum.filter(&(is_binary(&1) and &1 != ""))

    case Repo.query!(
           "SELECT status, incarnation, ended_reason, last_run_source FROM agent_loops WHERE group_id = $1 AND id = $2 FOR UPDATE",
           [workspace_id, loop_id]
         ) do
      %{rows: [["active", db_inc, _reason, _last_source]]}
      when is_integer(db_inc) and db_inc == expected_incarnation ->
        :ok

      %{rows: [["ended", db_inc, reason, db_last_source]]}
      when is_integer(db_inc) and db_inc == expected_incarnation and
             reason in ["max_runs", "ends_at"] and
             is_binary(db_last_source) and db_last_source != "" ->
        if db_last_source in sources do
          :ok
        else
          Repo.rollback(:stale_incarnation)
        end

      _ ->
        Repo.rollback(:stale_incarnation)
    end
  end

  defp do_refresh_cir_data_by_source(
         workspace_id,
         loop_id,
         schedule_id,
         expected_ui_ref,
         expected_incarnation,
         data,
         title
       ) do
    base_query =
      from(w in Row,
        where:
          w.workspace_id == ^workspace_id and is_nil(w.archived_at) and w.phase != "archived",
        select: w
      )

    query =
      cond do
        is_binary(loop_id) and is_binary(schedule_id) ->
          from(w in base_query, where: w.loop_id == ^loop_id or w.schedule_id == ^schedule_id)

        is_binary(loop_id) ->
          from(w in base_query, where: w.loop_id == ^loop_id)

        true ->
          from(w in base_query, where: w.schedule_id == ^schedule_id)
      end

    if not Repo.exists?(from(w in query, limit: 1)) do
      {:ok, 0}
    else
      now = now_ms()

      normalized_title =
        if is_binary(title) and String.trim(title) != "" do
          String.slice(String.trim(title), 0, @max_title_chars)
        else
          nil
        end

      case Repo.transaction(fn ->
             # Lock order: lock workspace row FIRST, then agent_loops row FOR UPDATE,
             # matching widget delete/update/attach paths so no PG deadlock can occur.
             HomeSpaces.lock_workspace!(workspace_id, now)

             if is_binary(loop_id) do
               verify_active_loop_incarnation!(workspace_id, loop_id, expected_incarnation)
             end

             candidates = Repo.all(query)

             cond do
               candidates == [] ->
                 {0, []}

               Enum.any?(candidates, fn row ->
                 not SalixStore.IntelligentUI.Compiler.cir_payload?(row.ui_payload)
               end) ->
                 Repo.rollback({:invalid_field, "data", "target widget is not a CIR v1 program"})

               is_binary(expected_ui_ref) and
                   Enum.any?(candidates, fn row -> row.ui_ref != expected_ui_ref end) ->
                 Repo.rollback(:stale_program)

               true ->
                 rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)

                 updated_rows =
                   Enum.map(candidates, fn row ->
                     updated_payload = Map.put(row.ui_payload, "data", data)

                     if byte_size(Jason.encode!(updated_payload)) > @max_ui_payload_bytes do
                       Repo.rollback({:invalid_field, "ui_payload", "exceeds 256 KiB"})
                     end

                     set_fields =
                       [
                         ui_payload: updated_payload,
                         revision: rev,
                         updated_at: now
                       ] ++
                         if(is_binary(normalized_title),
                           do: [title: normalized_title],
                           else: []
                         )

                     update_query =
                       if is_binary(expected_ui_ref) do
                         from(w in Row,
                           where:
                             w.workspace_id == ^workspace_id and w.id == ^row.id and
                               is_nil(w.archived_at) and w.phase != "archived" and
                               w.ui_ref == ^expected_ui_ref,
                           select: w
                         )
                       else
                         from(w in Row,
                           where:
                             w.workspace_id == ^workspace_id and w.id == ^row.id and
                               is_nil(w.archived_at) and w.phase != "archived",
                           select: w
                         )
                       end

                     case Repo.update_all(update_query, set: set_fields, inc: [view_rev: 1]) do
                       {1, [updated]} -> updated
                       _ -> Repo.rollback(:stale_program)
                     end
                   end)

                 {length(updated_rows), updated_rows}
             end
           end) do
        {:ok, {count, rows}} ->
          records_by_widget =
            case Enum.map(rows, & &1.id) do
              [] ->
                %{}

              widget_ids ->
                from(r in RecordRow,
                  where: r.workspace_id == ^workspace_id and r.widget_id in ^widget_ids,
                  order_by: [asc: r.key]
                )
                |> Repo.all()
                |> Enum.group_by(& &1.widget_id, &record_to_map/1)
            end

          task_ids_by_loop = loop_task_ids_by_loop_id(workspace_id, rows)

          rows
          |> Enum.map(fn row ->
            row
            |> to_map(Map.get(task_ids_by_loop, row.loop_id))
            |> Map.put("records", Map.get(records_by_widget, row.id, []))
          end)
          |> attach_source_statuses(workspace_id)
          |> Enum.each(fn record ->
            HomeEvents.broadcast(workspace_id, "widget.ui_refreshed", %{
              "widget" => record,
              "widget_id" => record["id"],
              "space_id" => record["space_id"],
              "ui_ref" => record["ui_ref"],
              "view_rev" => record["view_rev"],
              "revision" => record["revision"]
            })
          end)

          {:ok, count}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc false
  def to_map(%Row{} = row, source_loop_task_id \\ :auto) do
    normalized_kind =
      if row.kind != "builtin" and has_declarative_ui?(row.ui_ref, row.ui_payload),
        do: "custom_ui",
        else: row.kind

    resolved_loop_task_id =
      if source_loop_task_id == :auto,
        do: resolve_loop_task_id(row.workspace_id, row.loop_id),
        else: source_loop_task_id

    %{
      "id" => row.id,
      "workspace_id" => row.workspace_id,
      "space_id" => row.space_id,
      "kind" => normalized_kind,
      "size" => normalize_size(row.size),
      "sort_order" => row.sort_order,
      "col" => row.col || 0,
      "title" => row.title,
      "icon" => row.icon,
      "phase" => row.phase || "pinned",
      "placement_owner" => row.placement_owner || "user",
      "ui_ref" => row.ui_ref,
      "ui_payload" => SalixStore.IntelligentUI.MediaCAS.resign_cir_media(row.ui_payload),
      "view_rev" => row.view_rev || 1,
      "loop_id" => row.loop_id,
      "source_loop_task_id" => resolved_loop_task_id,
      "schedule_id" => row.schedule_id,
      "source_conversation_id" => row.source_conversation_id,
      "source_message_id" => row.source_message_id,
      "builtin_type" => row.builtin_type,
      "seed_key" => row.seed_key,
      "state_json" => strip_legacy_owns_source(row.state_json || %{}),
      "revision" => row.revision,
      "created_at" => row.created_at,
      "updated_at" => row.updated_at
    }
  end

  defp record_to_map(%RecordRow{} = row) do
    %{
      "widget_id" => row.widget_id,
      "key" => row.key,
      "value" => row.value,
      "updated_at" => row.updated_at,
      "by" => row.by
    }
  end

  defp list_records_raw(workspace_id, widget_id) do
    from(r in RecordRow,
      where: r.workspace_id == ^workspace_id and r.widget_id == ^widget_id,
      order_by: [asc: r.key],
      limit: @max_records_per_widget
    )
    |> Repo.all()
    |> Enum.map(&record_to_map/1)
  end

  defp rows_to_maps(_workspace_id, []), do: []

  defp rows_to_maps(workspace_id, rows) when is_list(rows) do
    task_ids_by_loop = loop_task_ids_by_loop_id(workspace_id, rows)
    Enum.map(rows, &to_map(&1, Map.get(task_ids_by_loop, &1.loop_id)))
  end

  defp resolve_loop_task_id(workspace_id, loop_id)
       when is_binary(workspace_id) and workspace_id != "" and is_binary(loop_id) and
              loop_id != "" do
    resolve_loop_conversation_id(workspace_id, loop_id, nil)
  end

  defp resolve_loop_task_id(_workspace_id, _loop_id), do: nil

  defp loop_task_ids_by_loop_id(workspace_id, rows) when is_list(rows) do
    loop_ids =
      rows
      |> Enum.map(& &1.loop_id)
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    if loop_ids == [] do
      %{}
    else
      %{rows: found} =
        Repo.query!(
          """
          SELECT id, task_conversation_id
          FROM agent_loops
          WHERE group_id = $1 AND id = ANY($2)
          """,
          [workspace_id, loop_ids]
        )

      Map.new(found, fn [id, task_conv_id] -> {id, task_conv_id} end)
    end
  rescue
    _ -> %{}
  end

  defp resolve_target_space(workspace_id, nil) do
    case HomeSpaces.get_default(workspace_id) do
      {:ok, %{"id" => space_id}} -> {:ok, space_id}
      error -> error
    end
  end

  defp resolve_target_space(workspace_id, ""), do: resolve_target_space(workspace_id, nil)
  defp resolve_target_space(_workspace_id, space_id) when is_binary(space_id), do: {:ok, space_id}

  defp resolve_target_space(_workspace_id, _),
    do: {:error, {:invalid_field, "space_id", "must be a string"}}

  defp space_active?(workspace_id, space_id) do
    from(s in HomeSpaces.Row,
      where: s.workspace_id == ^workspace_id and s.id == ^space_id and is_nil(s.archived_at),
      limit: 1
    )
    |> Repo.exists?()
  end

  defp resolve_ui_payload(workspace_id, ui_ref, payload, opts \\ [])

  defp resolve_ui_payload(_workspace_id, nil, nil, _opts), do: {:ok, nil}

  defp resolve_ui_payload(workspace_id, ui_ref, nil, opts)
       when is_binary(ui_ref) and ui_ref != "" do
    require_known? = Keyword.get(opts, :require_known_ui_ref, false)

    case get_ui_view(workspace_id, ui_ref) do
      {:ok, payload} ->
        {:ok, payload}

      :not_found ->
        if require_known? do
          {:error, {:invalid_field, "ui_ref", "unknown ui_ref in workspace"}}
        else
          {:ok, nil}
        end
    end
  end

  defp resolve_ui_payload(_workspace_id, _ui_ref, payload, _opts) when is_map(payload) do
    validate_ui_payload_map(payload)
  end

  defp resolve_ui_payload(_workspace_id, _ui_ref, _other, _opts),
    do: {:error, {:invalid_field, "ui_payload", "must be an object"}}

  defp maybe_backfill_ui_payload_from_state(phase, nil, state_json)
       when phase != "working" and is_map(state_json) do
    case attr(state_json, "part") do
      part when is_map(part) ->
        case validate_ui_payload_map(part) do
          {:ok, payload} -> payload
          {:error, _} -> nil
        end

      _ ->
        nil
    end
  end

  defp maybe_backfill_ui_payload_from_state(_phase, ui_payload, _state_json), do: ui_payload

  defp sanitize_cir_payload_for_validation(payload) when is_map(payload) do
    with {:ok, clean_data} <-
           if(is_map(payload["data"]),
             do: SalixStore.IntelligentUI.Compiler.sanitize_person_srcs(payload["data"]),
             else: {:ok, payload["data"]}
           ),
         {:ok, clean_state} <-
           if(is_map(payload["state"]),
             do: SalixStore.IntelligentUI.Compiler.sanitize_person_srcs(payload["state"]),
             else: {:ok, payload["state"]}
           ),
         {:ok, clean_nodes} <-
           if(is_list(payload["nodes"]),
             do: SalixStore.IntelligentUI.Compiler.sanitize_nodes_people_srcs(payload["nodes"]),
             else: {:ok, payload["nodes"]}
           ) do
      updated =
        payload
        |> then(fn p ->
          if Map.has_key?(p, "data"), do: Map.put(p, "data", clean_data), else: p
        end)
        |> then(fn p ->
          if Map.has_key?(p, "state"), do: Map.put(p, "state", clean_state), else: p
        end)
        |> then(fn p ->
          if Map.has_key?(p, "nodes"), do: Map.put(p, "nodes", clean_nodes), else: p
        end)

      {:ok, updated}
    end
  end

  defp validate_ui_payload_map(payload, opts \\ [])

  defp validate_ui_payload_map(payload, opts) when is_map(payload) and is_list(opts) do
    home_widget? = Keyword.get(opts, :home_widget, true) == true

    cond do
      Map.has_key?(payload, "html") or Map.has_key?(payload, :html) or
        Map.has_key?(payload, "script") or Map.has_key?(payload, :script) ->
        {:error, {:invalid_field, "ui_payload", "html/script markup is not permitted"}}

      byte_size(Jason.encode!(payload)) > @max_ui_payload_bytes ->
        {:error, {:invalid_field, "ui_payload", "exceeds 256 KiB"}}

      SalixStore.IntelligentUI.Compiler.cir_payload?(payload) ->
        with {:ok, sanitized_payload} <- sanitize_cir_payload_for_validation(payload),
             :ok <-
               SalixStore.IntelligentUI.Compiler.validate_cir(sanitized_payload,
                 home_widget: home_widget?
               ) do
          {:ok, SalixStore.IntelligentUI.MediaCAS.stabilize_cir_media(sanitized_payload)}
        else
          {:error, :depth_exceeded} ->
            {:error,
             {:invalid_field, "ui_payload.data", "CIR data exceeds maximum nesting depth of 16"}}

          {:error, field, message, _hint} ->
            {:error, {:invalid_field, "ui_payload.#{field}", message}}
        end

      true ->
        view = Map.get(payload, "view")

        case DynamicUIView.validate(view, Map.get(payload, "state")) do
          :ok ->
            {:ok, Map.put(payload, "view", DynamicUIView.normalize_icon_aliases(view))}

          {:error, field, message, _hint} ->
            {:error, {:invalid_field, "ui_payload.#{field}", message}}
        end
    end
  end

  defp validate_optional_ui_ref(nil), do: {:ok, nil}
  defp validate_optional_ui_ref(""), do: {:ok, nil}

  defp validate_optional_ui_ref(ui_ref) when is_binary(ui_ref) do
    trimmed = String.trim(ui_ref)

    if Regex.match?(@uuid_re, trimmed) do
      {:ok, trimmed}
    else
      {:error, {:invalid_field, "ui_ref", "must be a valid UUID"}}
    end
  end

  defp validate_optional_ui_ref(_),
    do: {:error, {:invalid_field, "ui_ref", "must be a valid UUID"}}

  defp resolve_title(title, _ui_payload, _kind, _builtin_type) when is_binary(title) do
    trimmed = String.trim(title)

    cond do
      String.length(trimmed) > @max_title_chars ->
        {:error, {:invalid_field, "title", "too long"}}

      trimmed != "" ->
        {:ok, trimmed}

      true ->
        {:ok, ""}
    end
  end

  defp resolve_title(nil, %{"format" => "cir/1"} = cir, _kind, _builtin_type) do
    {:ok, SalixStore.IntelligentUI.Compiler.extract_title(cir) || "Widget"}
  end

  defp resolve_title(nil, %{"view" => view}, _kind, _builtin_type) when is_map(view) do
    {:ok, DynamicUIView.extract_title(view) || "Widget"}
  end

  defp resolve_title(nil, %{"summary" => summary}, _kind, _builtin_type)
       when is_binary(summary) and summary != "" do
    {:ok, String.slice(String.trim(summary), 0, 80)}
  end

  defp resolve_title(nil, _ui_payload, "builtin", builtin_type) when is_binary(builtin_type) do
    {:ok, builtin_type}
  end

  defp resolve_title(nil, _ui_payload, _kind, _builtin_type), do: {:ok, "Widget"}

  defp resolve_title(_, _ui_payload, _kind, _builtin_type),
    do: {:error, {:invalid_field, "title", "must be a string"}}

  defp validate_widget_patch(workspace_id, attrs) do
    with {:ok, title_kv} <- maybe_validate(attrs, "title", :title, &validate_title/1),
         {:ok, icon_kv} <- maybe_validate(attrs, "icon", :icon, &validate_optional_icon/1),
         {:ok, phase_kv} <- maybe_validate(attrs, "phase", :phase, &validate_patch_phase/1),
         {:ok, size_kv} <- maybe_validate(attrs, "size", :size, &validate_size/1),
         {:ok, space_kv} <-
           maybe_validate(attrs, "space_id", :space_id, &validate_required_id(&1, "space_id")),
         {:ok, sort_kv} <-
           maybe_validate(attrs, "sort_order", :sort_order, &validate_sort_order/1),
         {:ok, col_kv} <- maybe_validate(attrs, "col", :col, &validate_col/1),
         {:ok, ui_ref_kv} <-
           maybe_validate(attrs, "ui_ref", :ui_ref, &validate_optional_ui_ref/1),
         {:ok, ui_payload_kv} <- maybe_resolve_patch_payload(workspace_id, attrs, ui_ref_kv),
         {:ok, loop_kv} <-
           maybe_validate(attrs, "loop_id", :loop_id, &validate_optional_id(&1, "loop_id")),
         {:ok, schedule_kv} <-
           maybe_validate(
             attrs,
             "schedule_id",
             :schedule_id,
             &validate_optional_id(&1, "schedule_id")
           ),
         {:ok, source_conversation_kv} <-
           maybe_validate(
             attrs,
             "source_conversation_id",
             :source_conversation_id,
             &validate_optional_id(&1, "source_conversation_id")
           ),
         {:ok, state_kv} <-
           maybe_validate(attrs, "state_json", :state_json, &validate_state_json/1) do
      updates =
        title_kv ++
          icon_kv ++
          phase_kv ++
          size_kv ++
          space_kv ++
          sort_kv ++
          col_kv ++
          ui_ref_kv ++
          ui_payload_kv ++
          loop_kv ++
          schedule_kv ++
          source_conversation_kv ++
          state_kv

      if updates == [] do
        {:error, :empty_patch}
      else
        bump_view_rev? = ui_ref_kv != [] or ui_payload_kv != []
        {:ok, updates, bump_view_rev?}
      end
    end
  end

  defp maybe_resolve_patch_payload(workspace_id, attrs, ui_ref_kv) do
    has_payload = Map.has_key?(attrs, "ui_payload") or Map.has_key?(attrs, :ui_payload)
    require_known? = attr(attrs, "require_known_ui_ref") == true
    ui_ref = Keyword.get(ui_ref_kv, :ui_ref)

    cond do
      has_payload ->
        case resolve_ui_payload(workspace_id, ui_ref, attr(attrs, "ui_payload"),
               require_known_ui_ref: require_known?
             ) do
          {:ok, payload} -> {:ok, [ui_payload: payload]}
          error -> error
        end

      ui_ref_kv != [] ->
        # Updating ui_ref without an explicit ui_payload MUST either resolve the new
        # tenant-scoped view payload or clear ui_payload to nil — never leave stale v1
        # ui_payload paired with a v2 ui_ref.
        case resolve_ui_payload(workspace_id, ui_ref, nil, require_known_ui_ref: require_known?) do
          {:ok, payload} -> {:ok, [ui_payload: payload]}
          error -> error
        end

      true ->
        {:ok, []}
    end
  end

  defp maybe_validate(attrs, key, field, validator) do
    if Map.has_key?(attrs, key) or Map.has_key?(attrs, field) do
      case validator.(attr(attrs, key)) do
        {:ok, val} -> {:ok, [{field, val}]}
        {:error, reason} -> {:error, reason}
      end
    else
      {:ok, []}
    end
  end

  defp validate_record_entries(entries) when map_size(entries) == 0 do
    {:error, {:invalid_field, "records", "must not be empty"}}
  end

  defp validate_record_entries(entries) when map_size(entries) > @max_records_per_widget do
    {:error, {:invalid_field, "records", "too many entries"}}
  end

  defp validate_record_entries(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn {key, value}, {:ok, acc} ->
      key_str = if is_atom(key), do: Atom.to_string(key), else: key

      cond do
        not is_binary(key_str) or String.trim(key_str) == "" or
            String.length(key_str) > @max_record_key_chars ->
          {:halt,
           {:error,
            {:invalid_field, "records.key", "must be a non-empty string up to 128 characters"}}}

        byte_size(Jason.encode!(value)) > @max_record_value_bytes ->
          {:halt, {:error, {:invalid_field, "records.#{key_str}", "value exceeds 16 KiB"}}}

        true ->
          {:cont, {:ok, [{String.trim(key_str), value} | acc]}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      error -> error
    end
  end

  defp validate_reorder_items(items) when length(items) > @max_widgets_per_workspace do
    {:error, {:invalid_field, "items", "too many items"}}
  end

  defp validate_reorder_items(items) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      if is_map(item) do
        with {:ok, id} <- validate_required_id(attr(item, "id"), "items[].id"),
             {:ok, space_id} <- validate_required_id(attr(item, "space_id"), "items[].space_id"),
             {:ok, sort_order} <- validate_sort_order(attr(item, "sort_order")),
             {:ok, col} <- validate_optional_col(attr(item, "col")),
             {:ok, size} <- validate_optional_size(attr(item, "size")) do
          {:cont,
           {:ok,
            [%{id: id, space_id: space_id, sort_order: sort_order, col: col, size: size} | acc]}}
        else
          error -> {:halt, error}
        end
      else
        {:halt, {:error, {:invalid_field, "items", "each item must be an object"}}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      error -> error
    end
  end

  defp validate_kind(kind) when kind in @kinds, do: {:ok, kind}

  defp validate_kind(_),
    do: {:error, {:invalid_field, "kind", "must be builtin, loop_ui, schedule_ui, or custom_ui"}}

  defp normalize_size(size) when size in @sizes, do: size
  defp normalize_size("regular"), do: "small"
  defp normalize_size("sm"), do: "small"
  defp normalize_size("md"), do: "medium"
  defp normalize_size("lg"), do: "large"
  defp normalize_size(_), do: "small"

  defp full_width_size?(size), do: normalize_size(size) in @full_width_sizes

  defp validate_size(size) when size in @sizes, do: {:ok, size}
  defp validate_size("regular"), do: {:ok, "small"}
  defp validate_size("sm"), do: {:ok, "small"}
  defp validate_size("md"), do: {:ok, "medium"}
  defp validate_size("lg"), do: {:ok, "large"}
  defp validate_size(_), do: {:error, {:invalid_field, "size", "must be small, medium, or large"}}

  defp validate_optional_size(nil), do: {:ok, nil}
  defp validate_optional_size(s), do: validate_size(s)

  defp validate_col(c) when c in [0, 1], do: {:ok, c}
  defp validate_col(_), do: {:error, {:invalid_field, "col", "must be 0 or 1"}}

  defp validate_optional_col(nil), do: {:ok, nil}
  defp validate_optional_col(c), do: validate_col(c)

  defp validate_phase(p) when p in @phases, do: {:ok, p}

  defp validate_phase(_),
    do: {:error, {:invalid_field, "phase", "must be working, pinned, done, or archived"}}

  defp validate_patch_phase(p) when p in ~w(working pinned done), do: {:ok, p}

  defp validate_patch_phase("archived"),
    do: {:error, {:invalid_field, "phase", "use delete to archive a widget"}}

  defp validate_patch_phase(_),
    do: {:error, {:invalid_field, "phase", "must be working, pinned, or done"}}

  defp validate_placement_owner(o) when o in @placement_owners, do: {:ok, o}

  defp validate_placement_owner(_),
    do: {:error, {:invalid_field, "placement_owner", "must be user or agent"}}

  defp validate_optional_icon(nil), do: {:ok, nil}
  defp validate_optional_icon(""), do: {:ok, nil}

  defp validate_optional_icon(icon) when is_binary(icon) do
    trimmed = String.trim(icon)

    cond do
      trimmed == "" ->
        {:ok, nil}

      String.starts_with?(trimmed, "https://") ->
        if DynamicUIView.valid_public_https_icon_url?(trimmed) do
          {:ok, trimmed}
        else
          {:error, {:invalid_field, "icon", "must be a public https:// URL"}}
        end

      String.length(trimmed) <= @max_icon_chars ->
        {:ok, trimmed}

      true ->
        {:error, {:invalid_field, "icon", "too long"}}
    end
  end

  defp validate_optional_icon(_), do: {:error, {:invalid_field, "icon", "must be a string"}}

  defp validate_title(title) when is_binary(title) do
    trimmed = String.trim(title)

    if String.length(trimmed) <= @max_title_chars do
      {:ok, trimmed}
    else
      {:error, {:invalid_field, "title", "too long"}}
    end
  end

  defp validate_title(_), do: {:error, {:invalid_field, "title", "must be a string"}}

  defp validate_sort_order(n) when is_integer(n) and n >= 0 and n <= 10_000, do: {:ok, n}

  defp validate_sort_order(_),
    do: {:error, {:invalid_field, "sort_order", "must be a non-negative integer"}}

  defp validate_optional_sort_order(nil), do: {:ok, nil}
  defp validate_optional_sort_order(n), do: validate_sort_order(n)

  defp validate_expected_revision(nil), do: {:ok, nil}
  defp validate_expected_revision(n) when is_integer(n) and n >= 1, do: {:ok, n}

  defp validate_expected_revision(_),
    do: {:error, {:invalid_field, "expected_revision", "must be a positive integer"}}

  defp validate_required_id(id, _field)
       when is_binary(id) and byte_size(id) > 0 and byte_size(id) <= 128,
       do: {:ok, id}

  defp validate_required_id(_, field),
    do: {:error, {:invalid_field, field, "must be a non-empty string"}}

  defp validate_optional_id(nil, _field), do: {:ok, nil}
  defp validate_optional_id("", _field), do: {:ok, nil}

  defp validate_optional_id(id, _field) when is_binary(id) and byte_size(id) <= 128,
    do: {:ok, id}

  defp validate_optional_id(_, field),
    do: {:error, {:invalid_field, field, "must be a string up to 128 bytes"}}

  defp validate_optional_source_message_id(nil), do: {:ok, nil}

  defp validate_optional_source_message_id(id) when is_binary(id) do
    trimmed = String.trim(id)

    cond do
      trimmed == "" ->
        {:ok, nil}

      String.length(trimmed) <= 255 ->
        {:ok, trimmed}

      true ->
        {:error, {:invalid_field, "source_message_id", "must be a string up to 255 characters"}}
    end
  end

  defp validate_optional_source_message_id(_),
    do: {:error, {:invalid_field, "source_message_id", "must be a string up to 255 characters"}}

  defp validate_optional_content_origin(nil), do: {:ok, nil}
  defp validate_optional_content_origin(""), do: {:ok, nil}
  defp validate_optional_content_origin("widget_refresh"), do: {:ok, "widget_refresh"}
  defp validate_optional_content_origin("user_edit"), do: {:ok, "user_edit"}

  defp validate_optional_content_origin(_),
    do: {:error, {:invalid_field, "content_origin", "must be widget_refresh or user_edit"}}

  defp apply_content_origin_to_updates(
         updates,
         %Row{} = existing,
         content_origin,
         allow_new_origin?
       ) do
    has_state? = Keyword.has_key?(updates, :state_json)
    existing_state = strip_legacy_owns_source(existing.state_json || %{})
    base_state = if has_state?, do: Keyword.get(updates, :state_json) || %{}, else: existing_state

    next_state =
      apply_content_origin_to_state(existing, base_state, content_origin, allow_new_origin?)

    if has_state? or next_state != (existing.state_json || %{}) do
      Keyword.put(updates, :state_json, next_state)
    else
      updates
    end
  end

  defp apply_content_origin_to_state(
         %Row{} = existing,
         base_state,
         incoming_content_origin,
         allow_new_origin?
       )
       when is_map(base_state) do
    existing_state = strip_legacy_owns_source(existing.state_json || %{})
    existing_origin = Map.get(existing_state, "_content_origin")

    existing_has_conv? =
      is_binary(existing.source_conversation_id) and existing.source_conversation_id != ""

    already_user_edited? = existing_origin == "user_edit" or existing_has_conv?

    requested_origin =
      if allow_new_origin? do
        incoming_content_origin ||
          case Map.get(base_state, "_content_origin") do
            val when val in ["widget_refresh", "user_edit"] -> val
            _ -> nil
          end
      else
        nil
      end

    final_origin =
      cond do
        already_user_edited? and (existing_origin == "user_edit" or not is_nil(requested_origin)) ->
          "user_edit"

        requested_origin == "user_edit" ->
          "user_edit"

        requested_origin == "widget_refresh" ->
          "widget_refresh"

        existing_origin in ["user_edit", "widget_refresh"] ->
          existing_origin

        true ->
          nil
      end

    base_clean = Map.delete(base_state, "_content_origin")

    if is_binary(final_origin) do
      Map.put(base_clean, "_content_origin", final_origin)
    else
      base_clean
    end
  end

  defp preserve_existing_provenance_in_patch(kw, %Row{} = existing) do
    existing_has_conv? =
      is_binary(existing.source_conversation_id) and existing.source_conversation_id != ""

    case Keyword.fetch(kw, :source_conversation_id) do
      {:ok, nil} -> Keyword.delete(kw, :source_conversation_id)
      {:ok, _} when existing_has_conv? -> Keyword.delete(kw, :source_conversation_id)
      _ -> kw
    end
  end

  defp validate_optional_client_id(nil), do: {:ok, nil}
  defp validate_optional_client_id(""), do: {:ok, nil}

  defp validate_optional_client_id(id) when is_binary(id) do
    if Regex.match?(@widget_client_id_re, id) do
      {:ok, id}
    else
      {:error, {:invalid_field, "id", "must match hwg_<uuid>"}}
    end
  end

  defp validate_optional_client_id(_), do: {:error, {:invalid_field, "id", "must be a string"}}

  defp validate_state_json(state) when is_map(state) do
    sanitized = strip_legacy_owns_source(state)

    if byte_size(Jason.encode!(sanitized)) <= @max_state_bytes do
      {:ok, sanitized}
    else
      {:error, {:invalid_field, "state_json", "exceeds 32 KiB"}}
    end
  end

  defp validate_state_json(_),
    do: {:error, {:invalid_field, "state_json", "must be a JSON object"}}

  defp present_string(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp present_string(_), do: nil

  defp attr(map, key) when is_map(map) and is_binary(key) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, String.to_existing_atom(key))
    end
  rescue
    ArgumentError -> nil
  end

  defp new_widget_id do
    "hwg_" <> new_uuid_v4()
  end

  defp new_uuid_v4 do
    <<a::32, b::16, _::4, c::12, _::2, d::14, e::48>> = SystemsRuntime.Proc.random_bytes(16)

    <<a::32, b::16, 4::4, c::12, 2::2, d::14, e::48>>
    |> Base.encode16(case: :lower)
    |> then(fn <<p1::binary-8, p2::binary-4, p3::binary-4, p4::binary-4, p5::binary-12>> ->
      "#{p1}-#{p2}-#{p3}-#{p4}-#{p5}"
    end)
  end

  defp strip_legacy_owns_source(state) when is_map(state) do
    state
    |> Map.delete("_owns_source")
    |> Map.delete(:_owns_source)
  end

  defp strip_legacy_owns_source(_), do: %{}

  defp apply_cleared_sources(%Row{} = row, %{
         cleared_loop?: cl,
         cleared_schedule?: cs,
         cleared_source_conv?: csc
       }) do
    row
    |> then(fn r -> if cl, do: %{r | loop_id: nil}, else: r end)
    |> then(fn r -> if cs, do: %{r | schedule_id: nil}, else: r end)
    |> then(fn r -> if csc, do: %{r | source_conversation_id: nil}, else: r end)
  end

  # Unified source attachment/reconciliation inside an active HomeSpaces.lock_workspace!/2
  # transaction under the strict global lock order:
  #   HomeSpaces.lock_workspace! -> all agent_loops locks -> all schedules FOR UPDATE (asc id).
  defp attach_sources_in_tx!(
         workspace_id,
         widget_id,
         loop_id,
         schedule_id,
         assert_owns_source?,
         now,
         opts \\ []
       ) do
    {attach_res, _detach_res} =
      reconcile_sources_in_tx!(
        workspace_id,
        widget_id,
        loop_id,
        schedule_id,
        assert_owns_source?,
        now,
        opts
      )

    attach_res
  end

  defp reconcile_sources_in_tx!(
         workspace_id,
         widget_id,
         loop_id,
         schedule_id,
         assert_owns_source?,
         now,
         opts
       ) do
    run_attach? = Keyword.get(opts, :run_attach?, true)
    explicit_loop? = Keyword.get(opts, :explicit_loop?, true)
    explicit_schedule? = Keyword.get(opts, :explicit_schedule?, true)
    loop_changed? = Keyword.get(opts, :loop_changed?, explicit_loop?)
    schedule_changed? = Keyword.get(opts, :schedule_changed?, explicit_schedule?)
    detach_loop_id = Keyword.get(opts, :detach_loop_id)
    detach_schedule_id = Keyword.get(opts, :detach_schedule_id)

    has_loop? = run_attach? and is_binary(loop_id) and loop_id != ""
    has_sched? = run_attach? and is_binary(schedule_id) and schedule_id != ""

    # Phase 1: read-only source validation (zero row locks).
    {loop_row, missing_loop?} =
      if has_loop? do
        case Repo.one(
               from(l in Loops.Row,
                 where: l.id == ^loop_id and l.group_id == ^workspace_id
               )
             ) do
          nil ->
            if explicit_loop? do
              Repo.rollback({:invalid_field, "loop_id", "loop not found in workspace"})
            else
              {nil, true}
            end

          %Loops.Row{} = row ->
            cfg = row.config || %{}
            owned? = is_binary(cfg["owned_by_widget_id"]) and cfg["owned_by_widget_id"] != ""

            if assert_owns_source? and not owned? do
              Repo.rollback(
                {:invalid_field, "owns_source", "cannot claim ownership of an independent loop"}
              )
            end

            {row, false}
        end
      else
        {nil, false}
      end

    {sched_row, missing_sched?} =
      if has_sched? do
        case Repo.one(Schedules.group_owned_query(schedule_id, workspace_id)) do
          nil ->
            if explicit_schedule? do
              Repo.rollback({:invalid_field, "schedule_id", "schedule not found in workspace"})
            else
              {nil, true}
            end

          %Schedules.Row{} = row ->
            attrs = row.attrs || %{}

            owned? =
              Schedules.widget_ownable?(row) and
                is_binary(attrs["owned_by_widget_id"]) and attrs["owned_by_widget_id"] != ""

            if assert_owns_source? and not owned? do
              Repo.rollback(
                {:invalid_field, "owns_source",
                 "cannot claim ownership of an independent or non-ownable schedule"}
              )
            end

            {row, false}
        end
      else
        {nil, false}
      end

    live_loop? = match?(%Loops.Row{status: s} when s in ["pending", "active", "paused"], loop_row)
    live_sched? = match?(%Schedules.Row{status: s} when s in ["active", "paused"], sched_row)

    # Reject:
    # 1. Explicit dual-source bindings (even if one source is already ended).
    # 2. Explicitly adding/changing a loop onto a widget that already has a live schedule
    #    (even if the incoming loop is ended).
    # 3. Explicitly adding/changing a schedule onto a widget that already has a live loop
    #    (even if the incoming schedule is ended).
    # Inherited legacy dual-source widgets remain updatable/restorable when neither source changes.
    if run_attach? and
         ((explicit_loop? and explicit_schedule? and has_loop? and has_sched?) or
            (loop_changed? and has_loop? and live_sched?) or
            (schedule_changed? and has_sched? and live_loop?)) do
      Repo.rollback(:already_bound)
    end

    clear_dead_loop? =
      run_attach? and
        (missing_loop? or (has_loop? and not live_loop? and live_sched? and not explicit_loop?))

    clear_dead_sched? =
      run_attach? and
        (missing_sched? or
           (has_sched? and not live_sched? and live_loop? and not explicit_schedule?))

    dead_loop_conv_id =
      if clear_dead_loop? and match?(%Loops.Row{}, loop_row),
        do: loop_row.task_conversation_id,
        else: nil

    cleared_source_conv? =
      if clear_dead_loop? or clear_dead_sched? do
        if clear_dead_loop? and is_binary(dead_loop_conv_id) and dead_loop_conv_id != "" do
          {_count, rows} =
            Repo.update_all(
              from(w in Row,
                where: w.workspace_id == ^workspace_id and w.id == ^widget_id,
                update: [
                  set: [
                    loop_id: nil,
                    source_conversation_id:
                      fragment(
                        "CASE WHEN ? = ? THEN NULL ELSE ? END",
                        w.source_conversation_id,
                        ^dead_loop_conv_id,
                        w.source_conversation_id
                      ),
                    updated_at: ^now
                  ]
                ],
                select: w.source_conversation_id
              ),
              []
            )

          match?([nil], rows)
        else
          clear_fields =
            [updated_at: now] ++
              if(clear_dead_loop?, do: [loop_id: nil], else: []) ++
              if(clear_dead_sched?, do: [schedule_id: nil], else: [])

          Repo.update_all(
            from(w in Row, where: w.workspace_id == ^workspace_id and w.id == ^widget_id),
            set: clear_fields
          )

          false
        end
      else
        false
      end

    # Phase 2: ALL agent_loops locks first (attach resume, then detach).
    {adopt_agent_id, source_resume_error} =
      if run_attach? and
           match?(%Loops.Row{status: "paused", paused_by: "widget_archived"}, loop_row) and
           not clear_dead_loop? do
        case Loops.resume_widget_archived_in_tx(loop_id, workspace_id, widget_id, now) do
          {:resumed_active, updated} -> {updated["agent_id"], nil}
          {:resumed_pending, _updated} -> {nil, nil}
          {:quota, _scope, _limit, _updated} -> {nil, "quota_exceeded"}
          {:agent_archived, _updated} -> {nil, "agent_archived"}
          {:unchanged, _} -> {nil, nil}
        end
      else
        {nil, nil}
      end

    detach_loop_outcome = detach_loop_in_tx!(workspace_id, widget_id, detach_loop_id, now)

    cleared_detached_source_conv? =
      if not clear_dead_loop? and is_binary(detach_loop_id) and detach_loop_id != "" and
           is_binary(detach_loop_outcome.task_conversation_id) and
           detach_loop_outcome.task_conversation_id != "" do
        detached_conv_id = detach_loop_outcome.task_conversation_id

        {count, _} =
          Repo.update_all(
            from(w in Row,
              where:
                w.workspace_id == ^workspace_id and w.id == ^widget_id and
                  w.source_conversation_id == ^detached_conv_id
            ),
            set: [source_conversation_id: nil, updated_at: now]
          )

        count > 0
      else
        false
      end

    # Phase 3: ALL schedules FOR UPDATE locks second (ascending ID order).
    resume_sched_id =
      if run_attach? and match?(%Schedules.Row{status: "paused"}, sched_row) and
           not clear_dead_sched? and
           get_in(sched_row.attrs || %{}, ["paused_by"]) == "widget_archived",
         do: schedule_id,
         else: nil

    sched_ids_to_lock =
      [resume_sched_id, detach_schedule_id]
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()
      |> Enum.sort()

    if sched_ids_to_lock != [] do
      _ =
        from(s in Schedules.Row,
          where: s.id in ^sched_ids_to_lock,
          order_by: [asc: s.id],
          lock: "FOR UPDATE",
          select: s.id
        )
        |> Repo.all()
    end

    if is_binary(resume_sched_id) do
      case Repo.one(
             from(s in Schedules.group_owned_query(resume_sched_id, workspace_id),
               lock: "FOR UPDATE"
             )
           ) do
        %Schedules.Row{
          status: "paused",
          attrs: %{"paused_by" => "widget_archived"} = locked_attrs
        } ->
          next_attrs =
            locked_attrs
            |> Map.drop(["paused_by", "paused_by_widget_id", "paused_at"])
            |> Map.put("owned_by_widget_id", widget_id)
            |> Map.put("owned_by_workspace_id", workspace_id)

          Repo.update_all(
            from(s in Schedules.Row, where: s.id == ^resume_sched_id),
            set: [
              status: "active",
              attrs: next_attrs,
              updated_at: now
            ]
          )

        _ ->
          :ok
      end
    end

    detach_schedule_outcome =
      detach_schedule_in_tx!(workspace_id, widget_id, detach_schedule_id, now)

    attach_res = %{
      adopt_agent_id: adopt_agent_id,
      source_resume_error: source_resume_error,
      source_missing: missing_loop? or missing_sched?,
      cleared_loop?: clear_dead_loop?,
      cleared_schedule?: clear_dead_sched?,
      cleared_source_conv?: cleared_source_conv? or cleared_detached_source_conv?
    }

    detach_res = %{
      loop: detach_loop_outcome,
      schedule: detach_schedule_outcome
    }

    {attach_res, detach_res}
  end

  # Unified source detachment shared by delete_with_meta/2 and rebind paths (update/3,
  # pin_working_placeholder/3, register_and_pin_view/5). Pauses any widget-owned source
  # (`owned_by_widget_id != nil` in `workspace_id`) whose active widget references drop to 0,
  # regardless of which widget originally created it. When active sharers remain and the
  # detached widget was the owner, transfers `owned_by_widget_id` to the earliest remaining
  # active sharer (`created_at ASC, id ASC`).
  defp detach_sources_in_tx!(workspace_id, widget_id, loop_id, schedule_id, now) do
    %{
      loop: detach_loop_in_tx!(workspace_id, widget_id, loop_id, now),
      schedule: detach_schedule_in_tx!(workspace_id, widget_id, schedule_id, now)
    }
  end

  defp detach_loop_in_tx!(_workspace_id, _widget_id, loop_id, _now)
       when not is_binary(loop_id) or loop_id == "" do
    %{paused_id: nil, release: nil, shared_still_active: false, task_conversation_id: nil}
  end

  defp detach_loop_in_tx!(workspace_id, widget_id, loop_id, now) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["agent_loops:" <> workspace_id])

    remaining_widget_ids =
      workspace_id
      |> active_widgets_for_loop_ordered(loop_id)
      |> Enum.map(&elem(&1, 0))

    loop_row =
      Repo.one(
        from(l in Loops.Row,
          where: l.id == ^loop_id and l.group_id == ^workspace_id,
          lock: "FOR UPDATE"
        )
      )

    cfg = if loop_row, do: loop_row.config || %{}, else: %{}
    is_owned? = is_binary(cfg["owned_by_widget_id"]) and cfg["owned_by_widget_id"] != ""

    cond do
      is_nil(loop_row) ->
        %{paused_id: nil, release: nil, shared_still_active: false, task_conversation_id: nil}

      remaining_widget_ids == [] and is_owned? and loop_row.status in ["active", "pending"] ->
        next_cfg =
          cfg
          |> Map.put("pause_reason", "widget_archived")
          |> Map.put("paused_at", now)
          |> Map.put("paused_by_widget_id", widget_id)
          |> Map.put("paused_from_status", loop_row.status)

        Repo.update_all(
          from(l in Loops.Row, where: l.id == ^loop_id and l.group_id == ^workspace_id),
          set: [
            status: "paused",
            paused_by: "widget_archived",
            config: next_cfg,
            updated_at: now
          ]
        )

        %{
          paused_id: loop_id,
          release: {loop_row.agent_id, loop_id},
          shared_still_active: false,
          task_conversation_id: loop_row.task_conversation_id
        }

      remaining_widget_ids == [] and is_owned? ->
        %{
          paused_id: nil,
          release: nil,
          shared_still_active: false,
          task_conversation_id: loop_row.task_conversation_id
        }

      true ->
        if is_owned? and match?([_ | _], remaining_widget_ids) do
          transfer_loop_owner_in_tx!(
            workspace_id,
            loop_row,
            widget_id,
            hd(remaining_widget_ids),
            now
          )
        end

        %{
          paused_id: nil,
          release: nil,
          shared_still_active: loop_row.status in ["active", "pending"],
          task_conversation_id: loop_row.task_conversation_id
        }
    end
  end

  defp detach_schedule_in_tx!(_workspace_id, _widget_id, schedule_id, _now)
       when not is_binary(schedule_id) or schedule_id == "" do
    %{paused_id: nil, shared_still_active: false}
  end

  defp detach_schedule_in_tx!(workspace_id, widget_id, schedule_id, now) do
    remaining_widget_ids = active_widget_ids_for_schedule_ordered(workspace_id, schedule_id)

    sched_row =
      Repo.one(
        from(s in Schedules.group_owned_query(schedule_id, workspace_id),
          lock: "FOR UPDATE"
        )
      )

    attrs = if sched_row, do: sched_row.attrs || %{}, else: %{}

    is_owned? =
      not is_nil(sched_row) and Schedules.widget_ownable?(sched_row) and
        is_binary(attrs["owned_by_widget_id"]) and attrs["owned_by_widget_id"] != ""

    cond do
      is_nil(sched_row) ->
        %{paused_id: nil, shared_still_active: false}

      remaining_widget_ids == [] and is_owned? and sched_row.status != "paused" ->
        next_attrs =
          attrs
          |> Map.put("owned_by_workspace_id", workspace_id)
          |> Map.put("paused_by", "widget_archived")
          |> Map.put("paused_by_widget_id", widget_id)
          |> Map.put("paused_at", now)

        Repo.update_all(
          from(s in Schedules.Row, where: s.id == ^schedule_id),
          set: [
            status: "paused",
            attrs: next_attrs,
            updated_at: now
          ]
        )

        %{paused_id: schedule_id, shared_still_active: false}

      remaining_widget_ids == [] and is_owned? ->
        %{paused_id: nil, shared_still_active: false}

      true ->
        if is_owned? and match?([_ | _], remaining_widget_ids) do
          transfer_schedule_owner_in_tx!(
            workspace_id,
            sched_row,
            widget_id,
            hd(remaining_widget_ids),
            now
          )
        end

        %{
          paused_id: nil,
          shared_still_active: sched_row.status != "paused"
        }
    end
  end

  defp dispatch_source_lifecycle_post_commit(attach_res, detach_res) do
    case detach_res do
      %{loop: %{release: {agent_id, paused_loop_id}}} ->
        notify_source_release(agent_id, paused_loop_id)

      _ ->
        :ok
    end

    case attach_res do
      %{adopt_agent_id: agent_id} when is_binary(agent_id) ->
        notify_source_adopt(agent_id)

      _ ->
        :ok
    end
  end

  defp notify_source_release(agent_id, loop_id)
       when is_binary(agent_id) and is_binary(loop_id) do
    case SystemsRuntime.get_env(:salix_store, :home_widget_source_lifecycle_mod) do
      mod when is_atom(mod) and not is_nil(mod) ->
        if Code.ensure_loaded?(mod) and function_exported?(mod, :release_after_pause, 2) do
          mod.release_after_pause(agent_id, loop_id)
        end

      _ ->
        :ok
    end
  rescue
    e ->
      Logger.warning("HomeWidgets source release callback failed: #{inspect(e.__struct__)}")
      :ok
  catch
    _, _ -> :ok
  end

  defp notify_source_release(_agent_id, _loop_id), do: :ok

  defp notify_source_adopt(agent_id) when is_binary(agent_id) do
    case SystemsRuntime.get_env(:salix_store, :home_widget_source_lifecycle_mod) do
      mod when is_atom(mod) and not is_nil(mod) ->
        if Code.ensure_loaded?(mod) and function_exported?(mod, :adopt_after_resume, 1) do
          mod.adopt_after_resume(agent_id)
        end

      _ ->
        :ok
    end
  rescue
    e ->
      Logger.warning("HomeWidgets source adopt callback failed: #{inspect(e.__struct__)}")
      :ok
  catch
    _, _ -> :ok
  end

  defp attach_source_status(widget, workspace_id) when is_map(widget) do
    [enriched] = attach_source_statuses([widget], workspace_id)
    enriched
  end

  defp attach_source_statuses([], _workspace_id), do: []

  defp attach_source_statuses(widgets, workspace_id) when is_list(widgets) do
    loop_ids =
      widgets
      |> Enum.map(& &1["loop_id"])
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    schedule_ids =
      widgets
      |> Enum.map(& &1["schedule_id"])
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    loop_statuses =
      if loop_ids == [] do
        %{}
      else
        from(l in Loops.Row,
          where: l.group_id == ^workspace_id and l.id in ^loop_ids,
          select: {l.id, l.status}
        )
        |> Repo.all()
        |> Map.new()
      end

    schedule_statuses =
      if schedule_ids == [] do
        %{}
      else
        from(s in Schedules.Row,
          where:
            s.id in ^schedule_ids and
              ((s.receiver == "task" and
                  fragment("? ->> 'agent_group_id' = ?", s.payload, ^workspace_id)) or
                 (s.receiver != "task" and
                    fragment(
                      "EXISTS (SELECT 1 FROM salix_agents a WHERE a.agent_id = ? AND a.group_id = ?)",
                      s.agent_id,
                      ^workspace_id
                    ))),
          select: {s.id, s.status}
        )
        |> Repo.all()
        |> Map.new()
      end

    Enum.map(widgets, fn widget ->
      status =
        Map.get(loop_statuses, widget["loop_id"]) ||
          Map.get(schedule_statuses, widget["schedule_id"])

      Map.put(widget, "source_status", status)
    end)
  rescue
    _ ->
      Enum.map(widgets, &Map.put_new(&1, "source_status", nil))
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp now_ms, do: SystemsClock.system_time(:millisecond)
  def system_refreshed_slack?(%Row{} = row), do: system_refreshed_slack?(to_map(row))

  def system_refreshed_slack?(%{"seed_key" => "app:slack"} = w) do
    content_origin = get_in(w, ["state_json", "_content_origin"])

    is_nil(w["loop_id"]) and is_nil(w["schedule_id"]) and is_nil(w["source_conversation_id"]) and
      content_origin != "user_edit" and
      (content_origin == "widget_refresh" or
         String.starts_with?(w["source_message_id"] || "", "widget_refresh:#{w["id"]}:"))
  end

  def system_refreshed_slack?(_), do: false
end
