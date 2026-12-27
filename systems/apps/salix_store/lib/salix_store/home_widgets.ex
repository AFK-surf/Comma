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

  alias SalixStore.{DynamicUIView, HomeEvents, HomeSpaces, Repo}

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
  @uuid_re ~r/^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/
  @kinds ~w(builtin loop_ui schedule_ui custom_ui)
  @sizes ~w(regular large)
  @phases ~w(working pinned done archived)
  @placement_owners ~w(user agent)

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

  @spec max_widgets_per_space() :: pos_integer()
  def max_widgets_per_space, do: @max_widgets_per_space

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
         {:ok, validated_payload} <- validate_ui_payload_map(payload) do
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
    e ->
      Logger.error("HomeWidgets.register_ui_view failed: #{inspect(e.__struct__)}")
      {:error, :unavailable}
  end

  def register_ui_view(_workspace_id, _ui_ref, _payload), do: {:error, :invalid_arguments}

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
    {spaces, workspace_rev, dismissed_raw} = fetch_spaces_and_meta(workspace_id)

    {spaces, workspace_rev, dismissed_raw} =
      if spaces == [] do
        :ok = HomeSpaces.ensure_default_space(workspace_id)
        fetch_spaces_and_meta(workspace_id)
      else
        {spaces, workspace_rev, dismissed_raw}
      end

    active_space_ids = MapSet.new(spaces, & &1["id"])

    widgets =
      fetch_widgets_with_records(workspace_id)
      |> Enum.filter(&MapSet.member?(active_space_ids, &1["space_id"]))

    active_builtin_types =
      widgets
      |> Enum.map(& &1["builtin_type"])
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    dismissed_builtin_types =
      Enum.reject(dismissed_raw, &MapSet.member?(active_builtin_types, &1))

    {:ok,
     %{
       "workspace_id" => workspace_id,
       "revision" => workspace_rev,
       "spaces" => spaces,
       "widgets" => widgets,
       "dismissed_builtin_types" => dismissed_builtin_types
     }}
  rescue
    e ->
      Logger.error("HomeWidgets.get_layout failed: #{inspect(e.__struct__)}")
      {:error, :unavailable}
  end

  def get_layout(_workspace_id), do: {:error, :invalid_workspace_id}

  defp fetch_spaces_and_meta(workspace_id) do
    %{rows: [[spaces_json, workspace_rev, dismissed_json]]} =
      Repo.query!(
        """
        SELECT
          COALESCE(
            (
              SELECT jsonb_agg(to_jsonb(s) ORDER BY s.sort_order ASC, s.created_at ASC)
              FROM (
                SELECT
                  id, workspace_id, name, icon, theme, sort_order,
                  is_default, revision, created_at, updated_at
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
          ) AS dismissed_builtin_types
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

    {spaces, workspace_rev || 0, dismissed_json || []}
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
          w.schedule_id,
          w.source_conversation_id,
          w.source_message_id,
          w.builtin_type,
          w.state_json,
          w.revision,
          w.created_at,
          w.updated_at,
          COALESCE(r.records, '[]'::jsonb) AS records
        FROM (
          SELECT
            id, workspace_id, space_id, kind, size, sort_order, col, title, icon,
            phase, placement_owner, ui_ref, ui_payload, view_rev, loop_id,
            schedule_id, source_conversation_id, source_message_id, builtin_type,
            state_json, revision, created_at, updated_at
          FROM home_widgets
          WHERE workspace_id = $1 AND archived_at IS NULL
          ORDER BY sort_order ASC, col ASC, created_at ASC
          LIMIT $2
        ) w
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
                        schedule_id,
                        source_conversation_id,
                        source_message_id,
                        builtin_type,
                        state_json,
                        revision,
                        created_at,
                        updated_at,
                        records
                      ] ->
      %{
        "id" => id,
        "workspace_id" => ws_id,
        "space_id" => space_id,
        "kind" => kind,
        "size" => size,
        "sort_order" => sort_order,
        "col" => col || 0,
        "title" => title,
        "icon" => icon,
        "phase" => phase || "pinned",
        "placement_owner" => placement_owner || "user",
        "ui_ref" => ui_ref,
        "ui_payload" => ui_payload,
        "view_rev" => view_rev || 1,
        "loop_id" => loop_id,
        "schedule_id" => schedule_id,
        "source_conversation_id" => source_conversation_id,
        "source_message_id" => source_message_id,
        "builtin_type" => builtin_type,
        "state_json" => state_json || %{},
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

    {:ok, Repo.all(query) |> Enum.map(&to_map/1)}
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
        {:ok, row |> to_map() |> Map.put("records", records)}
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
         {:ok, kind} <- validate_kind(attr(attrs, "kind")),
         {:ok, size} <- validate_size(attr(attrs, "size") || "regular"),
         {:ok, col} <- validate_col(attr(attrs, "col") || 0),
         {:ok, phase} <- validate_phase(attr(attrs, "phase") || "pinned"),
         {:ok, placement_owner} <-
           validate_placement_owner(attr(attrs, "placement_owner") || "user"),
         {:ok, icon} <- validate_optional_icon(attr(attrs, "icon")),
         {:ok, ui_ref} <- validate_optional_ui_ref(attr(attrs, "ui_ref")),
         {:ok, ui_payload} <-
           resolve_ui_payload(workspace_id, ui_ref, attr(attrs, "ui_payload"),
             require_known_ui_ref: placement_owner == "agent"
           ),
         {:ok, title} <-
           resolve_title(attr(attrs, "title"), ui_payload, kind, attr(attrs, "builtin_type")),
         {:ok, loop_id} <- validate_optional_id(attr(attrs, "loop_id"), "loop_id"),
         {:ok, schedule_id} <- validate_optional_id(attr(attrs, "schedule_id"), "schedule_id"),
         {:ok, source_conversation_id} <-
           validate_optional_id(attr(attrs, "source_conversation_id"), "source_conversation_id"),
         {:ok, source_message_id} <-
           validate_optional_id(attr(attrs, "source_message_id"), "source_message_id"),
         {:ok, builtin_type} <- validate_optional_id(attr(attrs, "builtin_type"), "builtin_type"),
         {:ok, state_json} <- validate_state_json(attr(attrs, "state_json") || %{}) do
      now = now_ms()
      id = client_id || new_widget_id()

      result =
        Repo.transaction(fn ->
          existing_row = if client_id, do: Repo.get(Row, client_id), else: nil

          cond do
            existing_row && existing_row.workspace_id != workspace_id ->
              Repo.rollback(:conflict)

            existing_row && is_nil(existing_row.archived_at) ->
              {:existing, existing_row}

            existing_row ->
              unless space_active?(workspace_id, space_id) do
                Repo.rollback(:space_not_found)
              end

              space_widgets =
                from(w in Row,
                  where:
                    w.workspace_id == ^workspace_id and w.space_id == ^space_id and
                      is_nil(w.archived_at) and w.phase != "archived",
                  select: w.sort_order
                )
                |> Repo.all()

              if length(space_widgets) >= @max_widgets_per_space do
                Repo.rollback(:widget_limit_reached)
              end

              sort_order =
                case attr(attrs, "sort_order") do
                  n when is_integer(n) and n >= 0 -> n
                  _ -> existing_row.sort_order
                end

              rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)
              merged_state = Map.merge(existing_row.state_json || %{}, state_json)

              restored_ui_payload =
                cond do
                  not is_nil(ui_payload) -> ui_payload
                  ui_ref == existing_row.ui_ref -> existing_row.ui_payload
                  true -> nil
                end

              {_count, [restored]} =
                Repo.update_all(
                  from(w in Row,
                    where: w.workspace_id == ^workspace_id and w.id == ^client_id,
                    select: w
                  ),
                  set: [
                    space_id: space_id,
                    size: size,
                    sort_order: sort_order,
                    col: col,
                    title: title,
                    icon: icon,
                    phase: phase,
                    ui_ref: ui_ref || existing_row.ui_ref,
                    ui_payload: restored_ui_payload,
                    state_json: merged_state,
                    archived_at: nil,
                    revision: rev,
                    updated_at: now
                  ]
                )

              {:created, restored}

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

              space_widgets =
                from(w in Row,
                  where:
                    w.workspace_id == ^workspace_id and w.space_id == ^space_id and
                      is_nil(w.archived_at) and w.phase != "archived",
                  select: w.sort_order
                )
                |> Repo.all()

              if length(space_widgets) >= @max_widgets_per_space do
                Repo.rollback(:widget_limit_reached)
              end

              sort_order =
                case attr(attrs, "sort_order") do
                  n when is_integer(n) and n >= 0 -> n
                  _ -> if(space_widgets == [], do: 0, else: Enum.max(space_widgets) + 1)
                end

              rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)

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

              {:created, Repo.insert!(row)}
          end
        end)

      case result do
        {:ok, {:existing, row}} ->
          records = list_records_raw(workspace_id, row.id)
          {:ok, row |> to_map() |> Map.put("records", records)}

        {:ok, {:created, row}} ->
          records = list_records_raw(workspace_id, row.id)
          record = row |> to_map() |> Map.put("records", records)

          HomeEvents.broadcast(workspace_id, "widget.created", %{
            "widget" => record,
            "widget_id" => record["id"],
            "space_id" => record["space_id"],
            "revision" => record["revision"]
          })

          {:ok, record}

        {:error, reason} ->
          {:error, reason}
      end
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def create(_workspace_id, _attrs), do: {:error, :invalid_arguments}

  @doc """
  Updates an active Widget (`title`, `icon`, `phase`, `size`, `space_id`, `sort_order`,
  `col`, `ui_ref`, `ui_payload`, `loop_id`, `schedule_id`, `state_json`).

  Concurrency:
  - `expected_revision`: fences any mutation against stale `revision`.
  - `base_view_rev`: fences content updates (`ui_ref`/`ui_payload`) against stale `view_rev`
    without colliding with Placement-only changes (spec §11.4).
  """
  @spec update(String.t(), String.t(), map()) :: {:ok, widget_record()} | {:error, term()}
  def update(workspace_id, widget_id, attrs)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(widget_id) and
             widget_id != "" and is_map(attrs) do
    with {:ok, updates, bump_view_rev?} <- validate_widget_patch(workspace_id, attrs),
         {:ok, expected_revision} <- validate_expected_revision(attr(attrs, "expected_revision")),
         {:ok, base_view_rev} <- validate_expected_revision(attr(attrs, "base_view_rev")) do
      now = now_ms()
      target_space_id = Keyword.get(updates, :space_id)

      result =
        Repo.transaction(fn ->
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

          query =
            base_query
            |> maybe_filter_revision(expected_revision)
            |> maybe_filter_view_rev(base_view_rev)

          rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)
          set_fields = updates |> Keyword.put(:updated_at, now) |> Keyword.put(:revision, rev)
          inc_fields = if bump_view_rev?, do: [view_rev: 1], else: []

          update_opts =
            if inc_fields == [],
              do: [set: set_fields],
              else: [set: set_fields, inc: inc_fields]

          {count, rows} =
            Repo.update_all(
              from(w in query, select: w),
              update_opts
            )

          case {count, rows} do
            {1, [row]} ->
              row

            {0, _} ->
              case Repo.one(from(w in base_query, limit: 1)) do
                nil -> Repo.rollback(:not_found)
                latest -> Repo.rollback({:conflict, to_map(latest)})
              end
          end
        end)

      case result do
        {:ok, row} ->
          records = list_records_raw(workspace_id, widget_id)
          record = row |> to_map() |> Map.put("records", records)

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
  Upserts one or more persistent interaction records (`Record { widget_id, key, value, updated_at, by }`)
  on `widget_id`, and merges scalar values into `state_json` for backward compatibility.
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

      result =
        Repo.transaction(fn ->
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

          existing_keys =
            from(r in RecordRow,
              where: r.workspace_id == ^workspace_id and r.widget_id == ^widget_id,
              select: r.key
            )
            |> Repo.all()
            |> MapSet.new()

          new_key_count =
            Enum.count(validated, fn {key, value} ->
              not is_nil(value) and not MapSet.member?(existing_keys, key)
            end)

          if MapSet.size(existing_keys) + new_key_count > @max_records_per_widget do
            Repo.rollback(:record_limit_reached)
          end

          Enum.each(validated, fn
            {key, nil} ->
              Repo.delete_all(
                from(r in RecordRow,
                  where:
                    r.workspace_id == ^workspace_id and r.widget_id == ^widget_id and
                      r.key == ^key
                )
              )

            {key, value} ->
              row = %RecordRow{
                widget_id: widget_id,
                key: key,
                workspace_id: workspace_id,
                value: value,
                updated_at: now,
                by: actor
              }

              Repo.insert!(row,
                on_conflict: [set: [value: value, updated_at: now, by: actor]],
                conflict_target: [:widget_id, :key]
              )
          end)

          merged_state =
            Enum.reduce(validated, widget.state_json || %{}, fn
              {k, nil}, acc -> Map.delete(acc, k)
              {k, v}, acc -> Map.put(acc, k, v)
            end)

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
          widget_map = widget_row |> to_map() |> Map.put("records", all_records)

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
  def delete(workspace_id, widget_id)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(widget_id) and
             widget_id != "" do
    now = now_ms()

    result =
      Repo.transaction(fn ->
        rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)

        {count, rows} =
          Repo.update_all(
            from(w in Row,
              where:
                w.workspace_id == ^workspace_id and w.id == ^widget_id and is_nil(w.archived_at),
              select: w.space_id
            ),
            set: [archived_at: now, phase: "archived", revision: rev, updated_at: now]
          )

        case {count, rows} do
          {1, [space_id]} -> {space_id, rev}
          _ -> Repo.rollback(:not_found)
        end
      end)

    case result do
      {:ok, {space_id, rev}} ->
        HomeEvents.broadcast(workspace_id, "widget.deleted", %{
          "widget_id" => widget_id,
          "space_id" => space_id,
          "revision" => rev
        })

        :ok

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def delete(_workspace_id, _widget_id), do: {:error, :not_found}

  @doc """
  Atomically updates `space_id`, `sort_order`, optional `col`, and optional `size`
  for a batch of Widgets in `workspace_id`. Enforces space ownership and per-space
  capacity limits. Does not bump `view_rev` (Placement is independent of content).
  """
  @spec reorder(String.t(), [map()]) :: {:ok, [widget_record()]} | {:error, term()}
  def reorder(workspace_id, items)
      when is_binary(workspace_id) and workspace_id != "" and is_list(items) do
    with {:ok, normalized} <- validate_reorder_items(items) do
      now = now_ms()

      result =
        Repo.transaction(fn ->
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

          rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)

          updated_rows =
            Enum.reduce(normalized, [], fn item, acc ->
              set_fields =
                [
                  space_id: item.space_id,
                  sort_order: item.sort_order,
                  revision: rev,
                  updated_at: now
                ] ++
                  if(is_integer(item.col), do: [col: item.col], else: []) ++
                  if(item.size, do: [size: item.size], else: [])

              {_count, rows} =
                Repo.update_all(
                  from(w in Row,
                    where:
                      w.workspace_id == ^workspace_id and w.id == ^item.id and
                        is_nil(w.archived_at),
                    select: w
                  ),
                  set: set_fields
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

          Enum.reverse(updated_rows)
        end)

      case result do
        {:ok, rows} ->
          widgets = Enum.map(rows, &to_map/1)
          max_rev = Enum.reduce(widgets, 0, &max(&1["revision"] || 0, &2))

          HomeEvents.broadcast(workspace_id, "widgets.reordered", %{
            "widgets" => widgets,
            "revision" => max_rev
          })

          {:ok, widgets}

        {:error, reason} ->
          {:error, reason}
      end
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def reorder(_workspace_id, _items), do: {:error, :invalid_arguments}

  @doc """
  Atomically refreshes `ui_ref`, `ui_payload`, and `view_rev` in place for all
  active Widgets bound to `loop_id` or `schedule_id` within `workspace_id`,
  preserving all persistent `home_widget_records` and Placement, and broadcasts
  `widget.ui_refreshed` for each updated widget.
  """
  @spec refresh_by_source(String.t(), map(), String.t(), map() | nil, String.t() | nil) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def refresh_by_source(workspace_id, source, ui_ref, ui_payload \\ nil, title \\ nil)

  def refresh_by_source(workspace_id, source, ui_ref, ui_payload, title)
      when is_binary(workspace_id) and workspace_id != "" and is_map(source) and
             is_binary(ui_ref) and ui_ref != "" do
    loop_id = present_string(Map.get(source, :loop_id) || Map.get(source, "loop_id"))
    schedule_id = present_string(Map.get(source, :schedule_id) || Map.get(source, "schedule_id"))

    if is_nil(loop_id) and is_nil(schedule_id) do
      {:ok, 0}
    else
      with {:ok, validated_ui_ref} <- validate_optional_ui_ref(ui_ref),
           {:ok, normalized_payload} <-
             resolve_ui_payload(workspace_id, validated_ui_ref, ui_payload) do
        now = now_ms()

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

        {:ok, {count, rows}} =
          Repo.transaction(fn ->
            rev = HomeSpaces.bump_workspace_revision!(workspace_id, now)

            set_fields =
              [
                ui_ref: validated_ui_ref,
                ui_payload: normalized_payload,
                revision: rev,
                updated_at: now
              ] ++
                if(is_binary(title) and String.trim(title) != "",
                  do: [title: String.slice(String.trim(title), 0, @max_title_chars)],
                  else: []
                )

            Repo.update_all(
              query,
              set: set_fields,
              inc: [view_rev: 1]
            )
          end)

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

        Enum.each(rows, fn row ->
          record =
            row
            |> to_map()
            |> Map.put("records", Map.get(records_by_widget, row.id, []))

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
      end
    end
  rescue
    e ->
      Logger.error("HomeWidgets.refresh_by_source failed: #{inspect(e.__struct__)}")
      {:error, :unavailable}
  end

  def refresh_by_source(_workspace_id, _source, _ui_ref, _ui_payload, _title), do: {:ok, 0}

  @doc false
  def to_map(%Row{} = row) do
    %{
      "id" => row.id,
      "workspace_id" => row.workspace_id,
      "space_id" => row.space_id,
      "kind" => row.kind,
      "size" => row.size,
      "sort_order" => row.sort_order,
      "col" => row.col || 0,
      "title" => row.title,
      "icon" => row.icon,
      "phase" => row.phase || "pinned",
      "placement_owner" => row.placement_owner || "user",
      "ui_ref" => row.ui_ref,
      "ui_payload" => row.ui_payload,
      "view_rev" => row.view_rev || 1,
      "loop_id" => row.loop_id,
      "schedule_id" => row.schedule_id,
      "source_conversation_id" => row.source_conversation_id,
      "source_message_id" => row.source_message_id,
      "builtin_type" => row.builtin_type,
      "state_json" => row.state_json || %{},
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

  defp maybe_filter_revision(query, nil), do: query
  defp maybe_filter_revision(query, rev), do: from(w in query, where: w.revision == ^rev)

  defp maybe_filter_view_rev(query, nil), do: query
  defp maybe_filter_view_rev(query, rev), do: from(w in query, where: w.view_rev == ^rev)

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

  defp validate_ui_payload_map(payload) when is_map(payload) do
    cond do
      Map.has_key?(payload, "html") or Map.has_key?(payload, :html) or
        Map.has_key?(payload, "script") or Map.has_key?(payload, :script) ->
        {:error, {:invalid_field, "ui_payload", "html/script markup is not permitted"}}

      byte_size(Jason.encode!(payload)) > @max_ui_payload_bytes ->
        {:error, {:invalid_field, "ui_payload", "exceeds 256 KiB"}}

      true ->
        case DynamicUIView.validate(Map.get(payload, "view"), Map.get(payload, "state")) do
          :ok ->
            {:ok, payload}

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
         {:ok, phase_kv} <- maybe_validate(attrs, "phase", :phase, &validate_phase/1),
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

  defp validate_size(size) when size in @sizes, do: {:ok, size}
  defp validate_size("sm"), do: {:ok, "regular"}
  defp validate_size("md"), do: {:ok, "large"}
  defp validate_size("lg"), do: {:ok, "large"}
  defp validate_size(_), do: {:error, {:invalid_field, "size", "must be regular or large"}}

  defp validate_optional_size(nil), do: {:ok, nil}
  defp validate_optional_size(s), do: validate_size(s)

  defp validate_col(c) when c in [0, 1], do: {:ok, c}
  defp validate_col(_), do: {:error, {:invalid_field, "col", "must be 0 or 1"}}

  defp validate_optional_col(nil), do: {:ok, nil}
  defp validate_optional_col(c), do: validate_col(c)

  defp validate_phase(p) when p in @phases, do: {:ok, p}

  defp validate_phase(_),
    do: {:error, {:invalid_field, "phase", "must be working, pinned, done, or archived"}}

  defp validate_placement_owner(o) when o in @placement_owners, do: {:ok, o}

  defp validate_placement_owner(_),
    do: {:error, {:invalid_field, "placement_owner", "must be user or agent"}}

  defp validate_optional_icon(nil), do: {:ok, nil}
  defp validate_optional_icon(""), do: {:ok, nil}

  defp validate_optional_icon(icon) when is_binary(icon) do
    trimmed = String.trim(icon)

    if String.length(trimmed) <= @max_icon_chars do
      {:ok, trimmed}
    else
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

  defp validate_optional_client_id(nil), do: {:ok, nil}
  defp validate_optional_client_id(""), do: {:ok, nil}

  defp validate_optional_client_id(id) when is_binary(id) do
    if Regex.match?(~r/^[A-Za-z0-9_-]{4,64}$/, id) do
      {:ok, id}
    else
      {:error, {:invalid_field, "id", "must match ^[A-Za-z0-9_-]{4,64}$"}}
    end
  end

  defp validate_optional_client_id(_), do: {:error, {:invalid_field, "id", "must be a string"}}

  defp validate_state_json(state) when is_map(state) do
    if byte_size(Jason.encode!(state)) <= @max_state_bytes do
      {:ok, state}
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
    "hwg_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(12), padding: false)
  end

  defp now_ms, do: SystemsClock.system_time(:millisecond)
end
