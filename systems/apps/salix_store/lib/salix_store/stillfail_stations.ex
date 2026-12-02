defmodule SalixStore.StillfailStations do
  @moduledoc """
  Bounded Group-scoped candidate directory and index cursors for still.fail
  stations connected to a Group through a Comma connect (`device_kind`
  `stillfail`).

  Each row names one still.fail device of a Group under primary key
  `"stillfail-" <> device_id` (also used as `station_id` by
  `SalixStore.StationStatsIndex` and `SalixStore.StationTaskIndex`). Live
  connection status, display name, capabilities, and credentials remain
  authoritative on the single-key `SalixEnv.Registry` Device record; this table
  owns:

    * bounded Group membership (`register/4`, `list_device_ids/3`,
      `exists_in_group?/2`), so request paths never list-and-filter the shared
      Group device prefix;
    * atomic per-Group `workspace_id` uniqueness (`claim_workspace/4`);
    * Stats and Task index cursors (`stats_epoch`, `stats_through`,
      `index_epoch`, `index_through`).

  Removing the device removes the row and its index rows (`remove/1`).
  """

  import Ecto.Query

  alias SalixStore.Repo
  alias SalixStore.{StationStatsIndex, StationTaskIndex}

  @max_stations_per_group 16
  @workspace_uidx "salix_stillfail_stations_group_workspace_uidx"

  defmodule Station do
    @moduledoc "A still.fail station directory and index-cursor record of a Group."
    use Ecto.Schema

    @primary_key {:id, :string, autogenerate: false}
    @timestamps_opts [
      type: :utc_datetime_usec,
      autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
    ]

    schema "salix_stillfail_stations" do
      field(:tenant_id, :string)
      field(:group_id, :string)
      field(:device_id, :string)
      field(:workspace_id, :string)
      field(:stats_epoch, :string)
      field(:stats_through, :integer)
      field(:index_epoch, :string)
      field(:index_through, :integer)

      timestamps()
    end
  end

  @doc "Maximum still.fail connections a Group may mint."
  def max_stations_per_group, do: @max_stations_per_group

  @doc "The `station_id` of a still.fail device's index rows."
  def id(device_id) when is_binary(device_id), do: "stillfail-" <> device_id

  @doc "Whether `group_id` has room for another still.fail connection."
  @spec room_for(String.t(), String.t(), keyword()) ::
          :ok
          | {:error, :too_many_stillfail_stations}
          | {:error, {:stillfail_directory_unavailable, term()}}
  def room_for(tenant_id, group_id, opts \\ [])
      when is_binary(tenant_id) and is_binary(group_id) do
    max = Keyword.get(opts, :max, @max_stations_per_group)

    safe_repo(fn ->
      count =
        Repo.aggregate(
          from(s in Station, where: s.tenant_id == ^tenant_id and s.group_id == ^group_id),
          :count
        )

      if count < max, do: :ok, else: {:error, :too_many_stillfail_stations}
    end)
  end

  @doc """
  Registers a newly minted still.fail device in the Group's directory while
  enforcing the per-Group cap atomically.
  """
  @spec register(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, Station.t()}
          | {:error, :too_many_stillfail_stations}
          | {:error, :not_this_group}
          | {:error, {:stillfail_directory_unavailable, term()}}
  def register(tenant_id, group_id, device_id, opts \\ [])
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(device_id) do
    max = Keyword.get(opts, :max, @max_stations_per_group)
    station_id = id(device_id)

    safe_repo(fn ->
      case Repo.transaction(fn ->
             Repo.query!(
               "SELECT pg_advisory_xact_lock(hashtext('salix_stillfail_group:' || $1))",
               [group_id]
             )

             case Repo.get(Station, station_id) do
               %Station{tenant_id: ^tenant_id, group_id: ^group_id} = existing ->
                 existing

               %Station{} ->
                 Repo.rollback(:not_this_group)

               nil ->
                 count =
                   Repo.aggregate(
                     from(s in Station,
                       where: s.tenant_id == ^tenant_id and s.group_id == ^group_id
                     ),
                     :count
                   )

                 if count >= max do
                   Repo.rollback(:too_many_stillfail_stations)
                 else
                   now = SystemsClock.timestamp(:utc_datetime_usec)

                   Repo.insert_all(
                     Station,
                     [
                       %{
                         id: station_id,
                         tenant_id: tenant_id,
                         group_id: group_id,
                         device_id: device_id,
                         inserted_at: now,
                         updated_at: now
                       }
                     ],
                     on_conflict: :nothing,
                     conflict_target: [:id]
                   )

                   case Repo.get(Station, station_id) do
                     %Station{tenant_id: ^tenant_id, group_id: ^group_id} = created -> created
                     _ -> Repo.rollback(:not_this_group)
                   end
                 end
             end
           end) do
        {:ok, %Station{} = station} -> {:ok, station}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc "The record of a still.fail device of the Group, created idempotently if absent."
  def ensure(tenant_id, group_id, device_id)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(device_id) do
    station_id = id(device_id)
    now = SystemsClock.timestamp(:utc_datetime_usec)

    safe_repo(fn ->
      Repo.insert_all(
        Station,
        [
          %{
            id: station_id,
            tenant_id: tenant_id,
            group_id: group_id,
            device_id: device_id,
            inserted_at: now,
            updated_at: now
          }
        ],
        on_conflict: :nothing,
        conflict_target: [:id]
      )

      case Repo.get(Station, station_id) do
        %Station{tenant_id: ^tenant_id, group_id: ^group_id} = station -> {:ok, station}
        _ -> {:error, :not_this_group}
      end
    end)
  end

  @doc """
  Idempotent backfill write: inserts a missing row while preserving existing
  index cursors, and fills a missing `workspace_id` when no other device in the
  Group already holds that workspace.
  """
  @spec import_device(String.t(), String.t(), String.t(), String.t() | nil) ::
          {:ok, Station.t()}
          | {:error, :not_this_group}
          | {:error, {:stillfail_directory_unavailable, term()}}
  def import_device(tenant_id, group_id, device_id, workspace_id \\ nil)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(device_id) do
    with {:ok, station} <- ensure(tenant_id, group_id, device_id) do
      case normalize_workspace(workspace_id) do
        nil ->
          {:ok, station}

        ws when station.workspace_id == ws ->
          {:ok, station}

        ws when is_nil(station.workspace_id) ->
          case try_set_workspace(tenant_id, group_id, device_id, ws) do
            {:ok, updated} -> {:ok, updated}
            {:error, :unique_violation} -> {:ok, station}
            {:error, _} = error -> error
          end

        _other ->
          {:ok, station}
      end
    end
  end

  @doc """
  Atomically claims `(tenant_id, group_id, workspace_id)` for `device_id`.

  Reconnecting with the same `device_id` succeeds without conflict (`newly_claimed:
  false`). Connecting the same `workspace_id` in another Group succeeds. When
  another device in the same Group holds `workspace_id`, answers
  `{:error, {:workspace_held, holder_device_id}}`.
  """
  @spec claim_workspace(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, %{station: Station.t(), newly_claimed: boolean()}}
          | {:error, {:workspace_held, String.t() | nil}}
          | {:error, :not_this_group}
          | {:error, {:stillfail_directory_unavailable, term()}}
  def claim_workspace(tenant_id, group_id, device_id, workspace_id)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(device_id) and
             is_binary(workspace_id) do
    case normalize_workspace(workspace_id) do
      nil ->
        with {:ok, station} <- ensure(tenant_id, group_id, device_id),
             do: {:ok, %{station: station, newly_claimed: false}}

      ws ->
        with {:ok, station} <- ensure(tenant_id, group_id, device_id) do
          if station.workspace_id == ws do
            {:ok, %{station: station, newly_claimed: false}}
          else
            case try_set_workspace(tenant_id, group_id, device_id, ws) do
              {:ok, updated} ->
                {:ok, %{station: updated, newly_claimed: true}}

              {:error, :unique_violation} ->
                case workspace_holder(tenant_id, group_id, device_id, ws) do
                  {:ok, holder_id} -> {:error, {:workspace_held, holder_id}}
                  {:error, _} = error -> error
                end

              {:error, _} = error ->
                error
            end
          end
        end
    end
  end

  @doc """
  Releases a workspace claim made by `device_id` when a handshake fails before
  the Connector run is established. Only clears `workspace_id` if it still
  matches `workspace_id`.
  """
  @spec release_workspace_claim(String.t(), String.t(), String.t(), String.t()) ::
          :ok | {:error, {:stillfail_directory_unavailable, term()}}
  def release_workspace_claim(tenant_id, group_id, device_id, workspace_id)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(device_id) and
             is_binary(workspace_id) do
    station_id = id(device_id)
    now = SystemsClock.timestamp(:utc_datetime_usec)

    safe_repo(fn ->
      Repo.update_all(
        from(s in Station,
          where:
            s.id == ^station_id and s.tenant_id == ^tenant_id and s.group_id == ^group_id and
              s.workspace_id == ^workspace_id
        ),
        set: [workspace_id: nil, updated_at: now]
      )

      :ok
    end)
  end

  @doc "The `device_id` of another still.fail device in `(tenant_id, group_id)` holding `workspace_id`, else nil."
  @spec workspace_holder(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, String.t() | nil} | {:error, {:stillfail_directory_unavailable, term()}}
  def workspace_holder(tenant_id, group_id, exclude_device_id, workspace_id)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(exclude_device_id) and
             is_binary(workspace_id) do
    safe_repo(fn ->
      holder =
        Repo.one(
          from(s in Station,
            where:
              s.tenant_id == ^tenant_id and s.group_id == ^group_id and
                s.workspace_id == ^workspace_id and s.device_id != ^exclude_device_id,
            limit: 1,
            select: s.device_id
          )
        )

      {:ok, holder}
    end)
  end

  @doc "Whether `(tenant_id, group_id)` has at least one still.fail directory row."
  @spec exists_in_group?(String.t(), String.t()) ::
          {:ok, boolean()} | {:error, {:stillfail_directory_unavailable, term()}}
  def exists_in_group?(tenant_id, group_id)
      when is_binary(tenant_id) and is_binary(group_id) do
    safe_repo(fn ->
      {:ok,
       Repo.exists?(
         from(s in Station, where: s.tenant_id == ^tenant_id and s.group_id == ^group_id)
       )}
    end)
  end

  @doc """
  Lists still.fail `device_id` candidates for `(tenant_id, group_id)` in order.
  Pass `:limit` to cap the result; omitted returns all rows for the Group so
  legacy Groups above the mint cap are never silently truncated.
  """
  @spec list_device_ids(String.t(), String.t(), keyword()) ::
          {:ok, [String.t()]} | {:error, {:stillfail_directory_unavailable, term()}}
  def list_device_ids(tenant_id, group_id, opts \\ [])
      when is_binary(tenant_id) and is_binary(group_id) do
    limit = Keyword.get(opts, :limit)

    safe_repo(fn ->
      query =
        from(s in Station,
          where: s.tenant_id == ^tenant_id and s.group_id == ^group_id,
          order_by: [asc: s.device_id],
          select: s.device_id
        )

      query =
        if is_integer(limit) and limit > 0,
          do: from(s in query, limit: ^limit),
          else: query

      {:ok, Repo.all(query)}
    end)
  end

  @doc "Locks a still.fail station's record (inside the caller's transaction)."
  def lock(id) when is_binary(id),
    do: Repo.one(from(s in Station, where: s.id == ^id, lock: "FOR UPDATE"))

  @doc "Whether `device_id` is recorded as a still.fail station of `group_id`."
  def stillfail_device?(group_id, device_id)
      when is_binary(group_id) and is_binary(device_id) and device_id != "" do
    Repo.exists?(from(s in Station, where: s.id == ^id(device_id) and s.group_id == ^group_id))
  end

  def stillfail_device?(_group_id, _device_id), do: false

  @doc "Tenant- and Group-scoped check returning `{:ok, boolean()}` or directory error."
  @spec stillfail_device?(String.t(), String.t(), String.t()) ::
          {:ok, boolean()} | {:error, {:stillfail_directory_unavailable, term()}}
  def stillfail_device?(tenant_id, group_id, device_id)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(device_id) and
             device_id != "" do
    safe_repo(fn ->
      {:ok,
       Repo.exists?(
         from(s in Station,
           where: s.id == ^id(device_id) and s.tenant_id == ^tenant_id and s.group_id == ^group_id
         )
       )}
    end)
  end

  def stillfail_device?(_tenant_id, _group_id, _device_id), do: {:ok, false}

  @doc "Removes a still.fail device's record and its Stats index and Task index rows."
  def remove(device_id) when is_binary(device_id) do
    id = id(device_id)

    {:ok, _} =
      Repo.transaction(fn ->
        Repo.delete_all(from(r in StationStatsIndex.Row, where: r.station_id == ^id))
        Repo.delete_all(from(r in StationTaskIndex.Row, where: r.station_id == ^id))
        Repo.delete_all(from(s in Station, where: s.id == ^id))
      end)

    :ok
  end

  defp try_set_workspace(tenant_id, group_id, device_id, workspace_id) do
    station_id = id(device_id)
    now = SystemsClock.timestamp(:utc_datetime_usec)

    try do
      case Repo.update_all(
             from(s in Station,
               where:
                 s.id == ^station_id and s.tenant_id == ^tenant_id and s.group_id == ^group_id
             ),
             set: [workspace_id: workspace_id, updated_at: now]
           ) do
        {1, _} ->
          case Repo.get(Station, station_id) do
            %Station{tenant_id: ^tenant_id, group_id: ^group_id} = station -> {:ok, station}
            _ -> {:error, :not_this_group}
          end

        _ ->
          {:error, :not_this_group}
      end
    rescue
      e in Postgrex.Error ->
        if unique_workspace_violation?(e),
          do: {:error, :unique_violation},
          else: {:error, {:stillfail_directory_unavailable, Exception.message(e)}}

      e in DBConnection.ConnectionError ->
        {:error, {:stillfail_directory_unavailable, Exception.message(e)}}

      e in Ecto.QueryError ->
        {:error, {:stillfail_directory_unavailable, Exception.message(e)}}
    catch
      :exit, reason ->
        {:error, {:stillfail_directory_unavailable, reason}}
    end
  end

  defp unique_workspace_violation?(%Postgrex.Error{
         postgres: %{code: :unique_violation, constraint: @workspace_uidx}
       }),
       do: true

  defp unique_workspace_violation?(%Postgrex.Error{postgres: %{code: :unique_violation}}),
    do: true

  defp unique_workspace_violation?(_), do: false

  defp normalize_workspace(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_workspace(_), do: nil

  defp safe_repo(fun) do
    fun.()
  rescue
    e in [DBConnection.ConnectionError, Postgrex.Error, Ecto.QueryError] ->
      {:error, {:stillfail_directory_unavailable, Exception.message(e)}}
  catch
    :exit, reason ->
      {:error, {:stillfail_directory_unavailable, reason}}
  end
end
