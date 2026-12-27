defmodule SalixStore.HomeSpaces do
  @moduledoc """
  Postgres data access for Comma Home Spaces (`home_spaces`).

  Scoped by `workspace_id` (the workspace's canonical Salix Group ID).
  Named `HomeSpace` to avoid conflicting with Drive's `DriveSpace`.
  Theme schema aligns with Zan's coordinate-based mesh:
  `{ mode: "auto"|"light"|"dark", points: [{x, y}] (0..3), intensity: 0..1, grain: 0..1 }`.

  Deleting a non-default Space moves its active Widgets to the end of the
  workspace's default Space rather than deleting them (spec §4.3).
  """

  import Ecto.Query
  require Logger

  alias SalixStore.{HomeEvents, Repo}

  @max_spaces_per_workspace 24
  @max_name_chars 80
  @max_icon_chars 64
  @max_theme_points 3
  @theme_modes ~w(auto light dark)

  defmodule Row do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    schema "home_spaces" do
      field(:id, :string, primary_key: true)
      field(:workspace_id, :string)
      field(:name, :string)
      field(:icon, :string)
      field(:theme, :map)
      field(:sort_order, :integer)
      field(:is_default, :boolean)
      field(:archived_at, :integer)
      field(:revision, :integer)
      field(:created_at, :integer)
      field(:updated_at, :integer)
    end
  end

  @type space_record :: %{optional(String.t()) => term()}

  @spec max_spaces_per_workspace() :: pos_integer()
  def max_spaces_per_workspace, do: @max_spaces_per_workspace

  @doc false
  @spec bump_workspace_revision!(String.t(), integer()) :: pos_integer()
  def bump_workspace_revision!(workspace_id, now)
      when is_binary(workspace_id) and workspace_id != "" and is_integer(now) do
    %{rows: [[rev]]} =
      Repo.query!(
        """
        INSERT INTO home_workspace_revisions (workspace_id, revision, updated_at)
        VALUES ($1, 1, $2)
        ON CONFLICT (workspace_id)
        DO UPDATE SET
          revision = home_workspace_revisions.revision + 1,
          updated_at = EXCLUDED.updated_at
        RETURNING revision
        """,
        [workspace_id, now]
      )

    rev
  end

  @spec default_theme() :: map()
  def default_theme do
    %{
      "mode" => "auto",
      "points" => [],
      "intensity" => 0.0,
      "grain" => 0.0
    }
  end

  @doc """
  Lists all non-archived HomeSpaces for `workspace_id`, ordered by `sort_order, created_at`.
  Idempotently bootstraps a default HomeSpace when the workspace has none.
  """
  @spec list(String.t()) :: {:ok, [space_record()]} | {:error, term()}
  def list(workspace_id) when is_binary(workspace_id) and workspace_id != "" do
    case query_active(workspace_id) do
      [] ->
        with :ok <- ensure_default_space(workspace_id) do
          {:ok, Enum.map(query_active(workspace_id), &to_map/1)}
        end

      rows ->
        {:ok, Enum.map(rows, &to_map/1)}
    end
  rescue
    e ->
      Logger.error("HomeSpaces.list failed: #{inspect(e.__struct__)}")
      {:error, :unavailable}
  end

  def list(_workspace_id), do: {:error, :invalid_workspace_id}

  @doc "Returns the workspace's active default HomeSpace (bootstrapping one if absent)."
  @spec get_default(String.t()) :: {:ok, space_record()} | {:error, term()}
  def get_default(workspace_id) when is_binary(workspace_id) and workspace_id != "" do
    with {:ok, spaces} <- list(workspace_id) do
      case Enum.find(spaces, &(&1["is_default"] == true)) || List.first(spaces) do
        nil -> {:error, :not_found}
        space -> {:ok, space}
      end
    end
  end

  def get_default(_workspace_id), do: {:error, :invalid_workspace_id}

  @doc "Fetches one active HomeSpace scoped to `workspace_id`."
  @spec get(String.t(), String.t()) :: {:ok, space_record()} | {:error, term()}
  def get(workspace_id, space_id)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(space_id) and
             space_id != "" do
    query =
      from(s in Row,
        where: s.workspace_id == ^workspace_id and s.id == ^space_id and is_nil(s.archived_at),
        limit: 1
      )

    case Repo.one(query) do
      nil -> {:error, :not_found}
      row -> {:ok, to_map(row)}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def get(_workspace_id, _space_id), do: {:error, :not_found}

  @doc "Finds an active HomeSpace by case-insensitive name within `workspace_id`."
  @spec find_by_name(String.t(), String.t()) ::
          {:ok, space_record()} | {:error, :not_found | term()}
  def find_by_name(workspace_id, name)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(name) do
    target = name |> String.trim() |> String.downcase()

    if target == "" do
      {:error, :not_found}
    else
      with {:ok, spaces} <- list(workspace_id) do
        case Enum.find(spaces, &(String.downcase(&1["name"] || "") == target)) do
          nil -> {:error, :not_found}
          space -> {:ok, space}
        end
      end
    end
  end

  def find_by_name(_workspace_id, _name), do: {:error, :not_found}

  @doc "Creates a new HomeSpace in `workspace_id`. Enforces `@max_spaces_per_workspace`."
  @spec create(String.t(), map()) :: {:ok, space_record()} | {:error, term()}
  def create(workspace_id, attrs)
      when is_binary(workspace_id) and workspace_id != "" and is_map(attrs) do
    with {:ok, client_id} <- validate_optional_client_id(attr(attrs, "id")),
         {:ok, name} <- validate_name(attr(attrs, "name")),
         {:ok, icon} <- validate_icon(attr(attrs, "icon") || "home"),
         {:ok, theme} <- validate_theme(attr(attrs, "theme") || default_theme()),
         {:ok, _existing} <- list(workspace_id) do
      now = now_ms()
      id = client_id || new_space_id()

      result =
        Repo.transaction(fn ->
          existing_row = if client_id, do: Repo.get(Row, client_id), else: nil

          cond do
            existing_row && existing_row.workspace_id != workspace_id ->
              Repo.rollback(:conflict)

            existing_row && is_nil(existing_row.archived_at) ->
              {:existing, existing_row}

            existing_row ->
              active_rows = query_active(workspace_id)

              if length(active_rows) >= @max_spaces_per_workspace do
                Repo.rollback(:space_limit_reached)
              end

              sort_order =
                case attr(attrs, "sort_order") do
                  n when is_integer(n) and n >= 0 -> n
                  _ -> existing_row.sort_order
                end

              rev = bump_workspace_revision!(workspace_id, now)

              {_count, [restored]} =
                Repo.update_all(
                  from(s in Row,
                    where: s.workspace_id == ^workspace_id and s.id == ^client_id,
                    select: s
                  ),
                  set: [
                    name: name,
                    icon: icon,
                    theme: theme,
                    sort_order: sort_order,
                    archived_at: nil,
                    revision: rev,
                    updated_at: now
                  ]
                )

              {:created, restored}

            true ->
              active_rows = query_active(workspace_id)

              if length(active_rows) >= @max_spaces_per_workspace do
                Repo.rollback(:space_limit_reached)
              end

              sort_order =
                case attr(attrs, "sort_order") do
                  n when is_integer(n) and n >= 0 -> n
                  _ -> next_sort_order(active_rows)
                end

              rev = bump_workspace_revision!(workspace_id, now)

              row = %Row{
                id: id,
                workspace_id: workspace_id,
                name: name,
                icon: icon,
                theme: theme,
                sort_order: sort_order,
                is_default: false,
                archived_at: nil,
                revision: rev,
                created_at: now,
                updated_at: now
              }

              {:created, Repo.insert!(row)}
          end
        end)

      case result do
        {:ok, {:existing, row}} ->
          {:ok, to_map(row)}

        {:ok, {:created, row}} ->
          record = to_map(row)

          HomeEvents.broadcast(workspace_id, "space.created", %{
            "space" => record,
            "space_id" => record["id"],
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
  Updates an active HomeSpace (`name`, `icon`, `theme`, `sort_order`).
  Optionally enforces optimistic concurrency via `expected_revision`.
  """
  @spec update(String.t(), String.t(), map()) :: {:ok, space_record()} | {:error, term()}
  def update(workspace_id, space_id, attrs)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(space_id) and
             space_id != "" and is_map(attrs) do
    with {:ok, updates} <- validate_space_patch(attrs),
         {:ok, expected_revision} <- validate_expected_revision(attr(attrs, "expected_revision")) do
      now = now_ms()

      result =
        Repo.transaction(fn ->
          base_query =
            from(s in Row,
              where:
                s.workspace_id == ^workspace_id and s.id == ^space_id and is_nil(s.archived_at)
            )

          query =
            if is_integer(expected_revision) do
              from(s in base_query, where: s.revision == ^expected_revision)
            else
              base_query
            end

          rev = bump_workspace_revision!(workspace_id, now)
          set_fields = updates |> Keyword.put(:updated_at, now) |> Keyword.put(:revision, rev)

          {count, rows} =
            Repo.update_all(
              from(s in query, select: s),
              set: set_fields
            )

          case {count, rows} do
            {1, [row]} ->
              row

            {0, _} ->
              if Repo.exists?(base_query) do
                Repo.rollback(:conflict)
              else
                Repo.rollback(:not_found)
              end
          end
        end)

      case result do
        {:ok, row} ->
          record = to_map(row)

          HomeEvents.broadcast(workspace_id, "space.updated", %{
            "space" => record,
            "space_id" => record["id"],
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

  def update(_workspace_id, _space_id, _attrs), do: {:error, :invalid_arguments}

  @doc """
  Soft-archives a non-default HomeSpace and atomically moves its active Widgets
  to the end of the workspace's default HomeSpace (spec §4.3: deleting a Space
  never deletes its widgets).
  """
  @spec delete(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def delete(workspace_id, space_id)
      when is_binary(workspace_id) and workspace_id != "" and is_binary(space_id) and
             space_id != "" do
    now = now_ms()

    result =
      Repo.transaction(fn ->
        case Repo.one(
               from(s in Row,
                 where:
                   s.workspace_id == ^workspace_id and s.id == ^space_id and
                     is_nil(s.archived_at),
                 lock: "FOR UPDATE"
               )
             ) do
          nil ->
            Repo.rollback(:not_found)

          %Row{is_default: true} ->
            Repo.rollback(:cannot_delete_default_space)

          %Row{} ->
            default_space =
              Repo.one(
                from(s in Row,
                  where:
                    s.workspace_id == ^workspace_id and s.is_default == true and
                      is_nil(s.archived_at),
                  limit: 1
                )
              )

            if is_nil(default_space) do
              Repo.rollback(:default_space_missing)
            end

            rev = bump_workspace_revision!(workspace_id, now)

            default_max_order =
              from(w in SalixStore.HomeWidgets.Row,
                where:
                  w.workspace_id == ^workspace_id and w.space_id == ^default_space.id and
                    is_nil(w.archived_at),
                select: max(w.sort_order)
              )
              |> Repo.one()

            base_order = if is_integer(default_max_order), do: default_max_order + 1, else: 0

            moving_widgets =
              from(w in SalixStore.HomeWidgets.Row,
                where:
                  w.workspace_id == ^workspace_id and w.space_id == ^space_id and
                    is_nil(w.archived_at),
                order_by: [asc: w.sort_order, asc: w.col, asc: w.created_at]
              )
              |> Repo.all()

            moved_ids =
              moving_widgets
              |> Enum.with_index()
              |> Enum.map(fn {w, idx} ->
                Repo.update_all(
                  from(row in SalixStore.HomeWidgets.Row,
                    where: row.workspace_id == ^workspace_id and row.id == ^w.id
                  ),
                  set: [
                    space_id: default_space.id,
                    sort_order: base_order + idx,
                    revision: rev,
                    updated_at: now
                  ]
                )

                w.id
              end)

            Repo.update_all(
              from(s in Row, where: s.workspace_id == ^workspace_id and s.id == ^space_id),
              set: [archived_at: now, revision: rev, updated_at: now]
            )

            %{
              "space_id" => space_id,
              "moved_to_space_id" => default_space.id,
              "moved_widget_ids" => moved_ids,
              "revision" => rev
            }
        end
      end)

    case result do
      {:ok, payload} ->
        HomeEvents.broadcast(workspace_id, "space.deleted", payload)
        {:ok, payload}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def delete(_workspace_id, _space_id), do: {:error, :not_found}

  @doc "Atomically reorders active HomeSpaces for `workspace_id` given an ordered list of space IDs."
  @spec reorder(String.t(), [String.t()]) :: {:ok, [space_record()]} | {:error, term()}
  def reorder(workspace_id, space_ids)
      when is_binary(workspace_id) and workspace_id != "" and is_list(space_ids) do
    if Enum.all?(space_ids, &(is_binary(&1) and &1 != "")) and
         length(space_ids) <= @max_spaces_per_workspace do
      now = now_ms()
      unique_ids = Enum.uniq(space_ids)

      result =
        Repo.transaction(fn ->
          rev = bump_workspace_revision!(workspace_id, now)

          unique_ids
          |> Enum.with_index()
          |> Enum.each(fn {sid, idx} ->
            Repo.update_all(
              from(s in Row,
                where: s.workspace_id == ^workspace_id and s.id == ^sid and is_nil(s.archived_at)
              ),
              set: [sort_order: idx, revision: rev, updated_at: now]
            )
          end)

          {rev, query_active(workspace_id)}
        end)

      case result do
        {:ok, {rev, rows}} ->
          spaces = Enum.map(rows, &to_map/1)

          HomeEvents.broadcast(workspace_id, "spaces.reordered", %{
            "spaces" => spaces,
            "revision" => rev
          })

          {:ok, spaces}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :invalid_space_ids}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def reorder(_workspace_id, _space_ids), do: {:error, :invalid_arguments}

  @doc false
  def ensure_default_space(workspace_id) do
    now = now_ms()
    space_id = new_space_id()

    entry = %{
      id: space_id,
      workspace_id: workspace_id,
      name: "Home",
      icon: "home",
      theme: default_theme(),
      sort_order: 0,
      is_default: true,
      archived_at: nil,
      revision: 1,
      created_at: now,
      updated_at: now
    }

    # Unique partial index `home_spaces_workspace_default_uidx` guarantees
    # concurrent bootstraps never create duplicate default spaces.
    # Wrap insert + default `meetings` seed in one transaction so a crash
    # midway never leaves a default space without its builtin widget.
    Repo.transaction(fn ->
      case Repo.insert_all(
             Row,
             [entry],
             on_conflict: :nothing,
             conflict_target:
               {:unsafe_fragment,
                "(workspace_id) WHERE is_default = true AND archived_at IS NULL"}
           ) do
        {1, _} ->
          rev = bump_workspace_revision!(workspace_id, now)

          if rev > 1 do
            Repo.update_all(
              from(s in Row, where: s.workspace_id == ^workspace_id and s.id == ^space_id),
              set: [revision: rev]
            )
          end

          seed_default_builtin_widgets(workspace_id, space_id, now, rev)

        _ ->
          :ok
      end
    end)

    :ok
  end

  defp seed_default_builtin_widgets(workspace_id, space_id, now, rev) do
    meetings_widget = %{
      id: "hwg_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(12), padding: false),
      workspace_id: workspace_id,
      space_id: space_id,
      kind: "builtin",
      size: "regular",
      sort_order: 0,
      col: 0,
      title: "Meetings",
      icon: "calendar",
      phase: "pinned",
      placement_owner: "user",
      ui_ref: nil,
      ui_payload: nil,
      view_rev: 1,
      loop_id: nil,
      schedule_id: nil,
      source_conversation_id: nil,
      source_message_id: nil,
      builtin_type: "meetings",
      state_json: %{},
      revision: rev,
      archived_at: nil,
      created_at: now,
      updated_at: now
    }

    _ = Repo.insert_all("home_widgets", [meetings_widget], on_conflict: :nothing)
    :ok
  end

  @doc false
  def to_map(%Row{} = row) do
    %{
      "id" => row.id,
      "workspace_id" => row.workspace_id,
      "name" => row.name,
      "icon" => row.icon,
      "theme" => normalize_stored_theme(row.theme),
      "sort_order" => row.sort_order,
      "is_default" => row.is_default,
      "revision" => row.revision,
      "created_at" => row.created_at,
      "updated_at" => row.updated_at
    }
  end

  @doc false
  def normalize_stored_theme(theme) when is_map(theme) do
    case Map.get(theme, "points") do
      points when is_list(points) ->
        clamped =
          Enum.map(points, fn
            %{"x" => x, "y" => y} = pt when is_number(x) and is_number(y) ->
              pt |> Map.put("x", clamp_unit(x)) |> Map.put("y", clamp_unit(y))

            other ->
              other
          end)

        Map.put(theme, "points", clamped)

      _ ->
        theme
    end
  end

  def normalize_stored_theme(_), do: default_theme()

  defp clamp_unit(v) when v < 0, do: 0.0
  defp clamp_unit(v) when v > 1, do: 1.0
  defp clamp_unit(v), do: v

  defp query_active(workspace_id) do
    from(s in Row,
      where: s.workspace_id == ^workspace_id and is_nil(s.archived_at),
      order_by: [asc: s.sort_order, asc: s.created_at],
      limit: @max_spaces_per_workspace
    )
    |> Repo.all()
  end

  defp next_sort_order([]), do: 0

  defp next_sort_order(rows) do
    rows
    |> Enum.map(& &1.sort_order)
    |> Enum.max()
    |> Kernel.+(1)
  end

  defp validate_space_patch(attrs) do
    with {:ok, name_kv} <- maybe_validate(attrs, "name", :name, &validate_name/1),
         {:ok, icon_kv} <- maybe_validate(attrs, "icon", :icon, &validate_icon/1),
         {:ok, theme_kv} <- maybe_validate(attrs, "theme", :theme, &validate_theme/1),
         {:ok, sort_kv} <-
           maybe_validate(attrs, "sort_order", :sort_order, &validate_sort_order/1) do
      updates = name_kv ++ icon_kv ++ theme_kv ++ sort_kv

      if updates == [] do
        {:error, :empty_patch}
      else
        {:ok, updates}
      end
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

  defp validate_name(name) when is_binary(name) do
    trimmed = String.trim(name)

    cond do
      trimmed == "" -> {:error, {:invalid_field, "name", "must not be empty"}}
      String.length(trimmed) > @max_name_chars -> {:error, {:invalid_field, "name", "too long"}}
      true -> {:ok, trimmed}
    end
  end

  defp validate_name(_), do: {:error, {:invalid_field, "name", "must be a string"}}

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

  defp validate_icon(icon) when is_binary(icon) do
    trimmed = String.trim(icon)

    cond do
      trimmed == "" -> {:error, {:invalid_field, "icon", "must not be empty"}}
      String.length(trimmed) > @max_icon_chars -> {:error, {:invalid_field, "icon", "too long"}}
      true -> {:ok, trimmed}
    end
  end

  defp validate_icon(_), do: {:error, {:invalid_field, "icon", "must be a string"}}

  defp validate_sort_order(n) when is_integer(n) and n >= 0 and n <= 10_000, do: {:ok, n}

  defp validate_sort_order(_),
    do: {:error, {:invalid_field, "sort_order", "must be a non-negative integer"}}

  defp validate_expected_revision(nil), do: {:ok, nil}
  defp validate_expected_revision(n) when is_integer(n) and n >= 1, do: {:ok, n}

  defp validate_expected_revision(_),
    do: {:error, {:invalid_field, "expected_revision", "must be a positive integer"}}

  # Aligned with Zan's coordinate-based theme (spec §7 & §11.1):
  # `{ mode: "auto"|"light"|"dark", points: [{x, y}] (0..3), intensity: 0..1, grain: 0..1 }`.
  defp validate_theme(theme) when is_map(theme) do
    mode = Map.get(theme, "mode", Map.get(theme, :mode, "auto"))
    points = Map.get(theme, "points", Map.get(theme, :points, []))
    intensity = Map.get(theme, "intensity", Map.get(theme, :intensity, 0.0))
    grain = Map.get(theme, "grain", Map.get(theme, :grain, 0.0))
    preset = Map.get(theme, "preset", Map.get(theme, :preset))

    with true <-
           mode in @theme_modes or
             {:error, {:invalid_field, "theme.mode", "must be auto, light, or dark"}},
         true <-
           (is_number(intensity) and intensity >= 0 and intensity <= 1) or
             {:error, {:invalid_field, "theme.intensity", "must be between 0 and 1"}},
         true <-
           (is_number(grain) and grain >= 0 and grain <= 1) or
             {:error, {:invalid_field, "theme.grain", "must be between 0 and 1"}},
         {:ok, normalized_points} <- validate_theme_points(points),
         true <-
           is_nil(preset) or (is_binary(preset) and String.length(preset) <= 64) or
             {:error, {:invalid_field, "theme.preset", "invalid preset"}} do
      base = %{
        "mode" => mode,
        "points" => normalized_points,
        "intensity" => intensity,
        "grain" => grain
      }

      {:ok,
       if(is_binary(preset) and preset != "", do: Map.put(base, "preset", preset), else: base)}
    end
  end

  defp validate_theme(_), do: {:error, {:invalid_field, "theme", "must be an object"}}

  defp validate_theme_points(points)
       when is_list(points) and length(points) <= @max_theme_points do
    Enum.reduce_while(points, {:ok, []}, fn point, {:ok, acc} ->
      case validate_theme_point(point) do
        {:ok, p} -> {:cont, {:ok, [p | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      error -> error
    end
  end

  defp validate_theme_points(_),
    do:
      {:error,
       {:invalid_field, "theme.points", "must be a list of at most #{@max_theme_points} points"}}

  defp validate_theme_point(point) when is_map(point) do
    x = Map.get(point, "x", Map.get(point, :x))
    y = Map.get(point, "y", Map.get(point, :y))

    if is_number(x) and x >= 0 and x <= 1 and is_number(y) and y >= 0 and y <= 1 do
      {:ok, %{"x" => x, "y" => y}}
    else
      {:error, {:invalid_field, "theme.points", "each point requires numeric x, y in 0..1"}}
    end
  end

  defp validate_theme_point(_),
    do: {:error, {:invalid_field, "theme.points", "each point must be an object {x, y}"}}

  defp attr(map, key) when is_map(map) and is_binary(key) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, String.to_existing_atom(key))
    end
  rescue
    ArgumentError -> nil
  end

  defp new_space_id do
    "hsp_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(12), padding: false)
  end

  defp now_ms, do: SystemsClock.system_time(:millisecond)
end
