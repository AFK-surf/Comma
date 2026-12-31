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
  @max_linked_groups 500
  @max_owned_per_tenant 500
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
      field(:source_group_id, :string)
      field(:workspace_id, :string)
      field(:stats_epoch, :string)
      field(:stats_through, :integer)
      field(:stats_row_count, :integer)
      field(:index_epoch, :string)
      field(:index_through, :integer)
      field(:index_synced_at, :utc_datetime_usec)

      timestamps()
    end
  end

  @doc "Maximum still.fail connections a Group may mint."
  def max_stations_per_group, do: @max_stations_per_group

  @doc "The `station_id` of an owned still.fail device's index rows."
  def id(device_id) when is_binary(device_id), do: "stillfail-" <> device_id

  @doc "Primary key for a shared link row in `group_id` borrowing `device_id`."
  def link_id(group_id, device_id) when is_binary(group_id) and is_binary(device_id),
    do: "stillfail-link:" <> group_id <> ":" <> device_id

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
        {:ok, %Station{} = station} ->
          notify_group_linked(group_id)
          {:ok, station}

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  @doc """
  Atomically replaces a single owned, unclaimed still.fail station (`old_device_id`)
  in `(tenant_id, group_id)` with `new_device_id` under the Group's advisory lock.

  Verifies inside the transaction that `old_device_id` is still the sole row in
  `(tenant_id, group_id)`, has `source_group_id IS NULL` and `workspace_id IS NULL`,
  has no downstream shared links in other Groups, and satisfies `verify_fn.(old_row)`.
  If any condition no longer holds (e.g., the old device just claimed a workspace or
  connected), rolls back and returns `{:error, :too_many_stillfail_stations}`.
  """
  @spec replace_unclaimed_and_register(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          (Station.t() -> :ok | {:error, term()})
        ) ::
          {:ok, Station.t()}
          | {:error, :too_many_stillfail_stations}
          | {:error, :not_this_group}
          | {:error, term()}
  def replace_unclaimed_and_register(
        tenant_id,
        group_id,
        old_device_id,
        new_device_id,
        verify_fn \\ fn _row -> :ok end
      )
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(old_device_id) and
             is_binary(new_device_id) and is_function(verify_fn, 1) do
    new_station_id = id(new_device_id)

    safe_repo(fn ->
      case Repo.transaction(fn ->
             Repo.query!(
               "SELECT pg_advisory_xact_lock(hashtext('salix_stillfail_group:' || $1))",
               [group_id]
             )

             rows =
               Repo.all(
                 from(s in Station,
                   where: s.tenant_id == ^tenant_id and s.group_id == ^group_id,
                   lock: "FOR UPDATE"
                 )
               )

             old_row =
               case rows do
                 [
                   %Station{
                     device_id: ^old_device_id,
                     source_group_id: nil,
                     workspace_id: nil
                   } = row
                 ] ->
                   row

                 _other ->
                   Repo.rollback(:too_many_stillfail_stations)
               end

             has_downstream_links? =
               Repo.exists?(
                 from(s in Station,
                   where:
                     s.tenant_id == ^tenant_id and s.source_group_id == ^group_id and
                       s.device_id == ^old_device_id
                 )
               )

             if has_downstream_links?, do: Repo.rollback(:too_many_stillfail_stations)

             case verify_fn.(old_row) do
               :ok -> :ok
               {:error, reason} -> Repo.rollback(reason)
             end

             case Repo.delete_all(
                    from(s in Station,
                      where:
                        s.id == ^old_row.id and s.tenant_id == ^tenant_id and
                          s.group_id == ^group_id and is_nil(s.source_group_id) and
                          is_nil(s.workspace_id)
                    )
                  ) do
               {1, _} -> :ok
               _ -> Repo.rollback(:too_many_stillfail_stations)
             end

             now = SystemsClock.timestamp(:utc_datetime_usec)

             Repo.insert_all(
               Station,
               [
                 %{
                   id: new_station_id,
                   tenant_id: tenant_id,
                   group_id: group_id,
                   device_id: new_device_id,
                   inserted_at: now,
                   updated_at: now
                 }
               ],
               on_conflict: :nothing,
               conflict_target: [:id]
             )

             case Repo.get(Station, new_station_id) do
               %Station{tenant_id: ^tenant_id, group_id: ^group_id} = created -> created
               _ -> Repo.rollback(:not_this_group)
             end
           end) do
        {:ok, %Station{} = station} ->
          notify_group_linked(group_id)
          {:ok, station}

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  @doc """
  Atomically removes a single owned, unclaimed still.fail station (`device_id`)
  from `(tenant_id, group_id)` only if `source_group_id IS NULL`,
  `workspace_id IS NULL`, no downstream shared links exist, and
  `verify_fn.(row)` returns `:ok`. Returns `{:error, :already_connected}` when
  the row is already claimed, connected, or shared.
  """
  @spec remove_unclaimed_owned(
          String.t(),
          String.t(),
          String.t(),
          (Station.t() -> :ok | {:error, term()})
        ) ::
          {:ok, :removed}
          | {:error, :not_found}
          | {:error, :already_connected}
          | {:error, term()}
  def remove_unclaimed_owned(
        tenant_id,
        group_id,
        device_id,
        verify_fn \\ fn _row -> :ok end
      )
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(device_id) and
             is_function(verify_fn, 1) do
    safe_repo(fn ->
      case Repo.transaction(fn ->
             Repo.query!(
               "SELECT pg_advisory_xact_lock(hashtext('salix_stillfail_group:' || $1))",
               [group_id]
             )

             row =
               Repo.one(
                 from(s in Station,
                   where:
                     s.tenant_id == ^tenant_id and s.group_id == ^group_id and
                       s.device_id == ^device_id,
                   limit: 1,
                   lock: "FOR UPDATE"
                 )
               )

             case row do
               nil ->
                 Repo.rollback(:not_found)

               %Station{source_group_id: nil, workspace_id: nil} = owned ->
                 has_downstream_links? =
                   Repo.exists?(
                     from(s in Station,
                       where:
                         s.tenant_id == ^tenant_id and s.source_group_id == ^group_id and
                           s.device_id == ^device_id
                     )
                   )

                 if has_downstream_links?, do: Repo.rollback(:already_connected)

                 case verify_fn.(owned) do
                   :ok -> :ok
                   {:error, reason} -> Repo.rollback(reason)
                 end

                 case Repo.delete_all(
                        from(s in Station,
                          where:
                            s.id == ^owned.id and s.tenant_id == ^tenant_id and
                              s.group_id == ^group_id and is_nil(s.source_group_id) and
                              is_nil(s.workspace_id)
                        )
                      ) do
                   {1, _} -> :removed
                   _ -> Repo.rollback(:already_connected)
                 end

               %Station{} ->
                 Repo.rollback(:already_connected)
             end
           end) do
        {:ok, :removed} -> {:ok, :removed}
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

  When `require_registered: true` is passed (used for CFT connections), runs
  under the Group's advisory lock and refuses with `{:error, :not_registered}`
  if `device_id` is not currently registered in `(tenant_id, group_id)`, so a
  cancelled or replaced registration can never recreate a ghost directory row.
  """
  @spec claim_workspace(String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, %{station: Station.t(), newly_claimed: boolean()}}
          | {:error, {:workspace_held, String.t() | nil}}
          | {:error, :not_registered}
          | {:error, :not_this_group}
          | {:error, {:stillfail_directory_unavailable, term()}}
  def claim_workspace(tenant_id, group_id, device_id, workspace_id, opts \\ [])
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(device_id) and
             is_binary(workspace_id) and is_list(opts) do
    if Keyword.get(opts, :require_registered, false) do
      claim_workspace_registered(tenant_id, group_id, device_id, workspace_id)
    else
      claim_workspace_ensure(tenant_id, group_id, device_id, workspace_id)
    end
  end

  defp claim_workspace_ensure(tenant_id, group_id, device_id, workspace_id) do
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

  defp claim_workspace_registered(tenant_id, group_id, device_id, workspace_id) do
    station_id = id(device_id)
    ws = normalize_workspace(workspace_id)

    safe_repo(fn ->
      case Repo.transaction(fn ->
             Repo.query!(
               "SELECT pg_advisory_xact_lock(hashtext('salix_stillfail_group:' || $1))",
               [group_id]
             )

             case Repo.one(from(s in Station, where: s.id == ^station_id, lock: "FOR UPDATE")) do
               nil ->
                 Repo.rollback(:not_registered)

               %Station{tenant_id: ^tenant_id, group_id: ^group_id} = station ->
                 cond do
                   is_nil(ws) or station.workspace_id == ws ->
                     %{station: station, newly_claimed: false}

                   true ->
                     holder =
                       Repo.one(
                         from(s in Station,
                           where:
                             s.tenant_id == ^tenant_id and s.group_id == ^group_id and
                               s.workspace_id == ^ws and s.device_id != ^device_id,
                           limit: 1,
                           select: s.device_id
                         )
                       )

                     if holder do
                       Repo.rollback({:workspace_held, holder})
                     else
                       now = SystemsClock.timestamp(:utc_datetime_usec)

                       case Repo.update_all(
                              from(s in Station,
                                where:
                                  s.id == ^station_id and s.tenant_id == ^tenant_id and
                                    s.group_id == ^group_id
                              ),
                              set: [workspace_id: ws, updated_at: now]
                            ) do
                         {1, _} ->
                           updated = Repo.get!(Station, station_id)
                           %{station: updated, newly_claimed: true}

                         _ ->
                           Repo.rollback(:not_registered)
                       end
                     end
                 end

               %Station{} ->
                 Repo.rollback(:not_this_group)
             end
           end) do
        {:ok, result} -> {:ok, result}
        {:error, reason} -> {:error, reason}
      end
    end)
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
  Whether `(tenant_id, group_id)` has at least one paired still.fail station
  that has claimed a Monoid `workspace_id` (indexed `(tenant_id, group_id)` read,
  zero S3 calls).
  """
  @spec has_claimed_workspace?(String.t(), String.t()) ::
          {:ok, boolean()} | {:error, {:stillfail_directory_unavailable, term()}}
  def has_claimed_workspace?(tenant_id, group_id)
      when is_binary(tenant_id) and is_binary(group_id) do
    safe_repo(fn ->
      {:ok,
       Repo.exists?(
         from(s in Station,
           where:
             s.tenant_id == ^tenant_id and s.group_id == ^group_id and
               not is_nil(s.workspace_id) and s.workspace_id != ""
         )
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

  @doc """
  Lists still.fail `Station` records for `(tenant_id, group_id)` in order.
  Pass `:limit` to cap the result.
  """
  @spec list_stations(String.t(), String.t(), keyword()) ::
          {:ok, [Station.t()]} | {:error, {:stillfail_directory_unavailable, term()}}
  def list_stations(tenant_id, group_id, opts \\ [])
      when is_binary(tenant_id) and is_binary(group_id) do
    limit = Keyword.get(opts, :limit)

    safe_repo(fn ->
      query =
        from(s in Station,
          where: s.tenant_id == ^tenant_id and s.group_id == ^group_id,
          order_by: [asc: s.device_id]
        )

      query =
        if is_integer(limit) and limit > 0,
          do: from(s in query, limit: ^limit),
          else: query

      {:ok, Repo.all(query)}
    end)
  end

  @doc """
  Lists owned (`source_group_id IS NULL`) still.fail `Station` records for
  `tenant_id`, bounded by `:limit` (default #{@max_owned_per_tenant}).
  """
  @spec list_owned_by_tenant(String.t(), keyword()) ::
          {:ok, [Station.t()]} | {:error, {:stillfail_directory_unavailable, term()}}
  def list_owned_by_tenant(tenant_id, opts \\ []) when is_binary(tenant_id) do
    limit =
      opts
      |> Keyword.get(:limit, @max_owned_per_tenant)
      |> min(@max_owned_per_tenant)
      |> max(1)

    safe_repo(fn ->
      rows =
        Repo.all(
          from(s in Station,
            where: s.tenant_id == ^tenant_id and is_nil(s.source_group_id),
            order_by: [asc: s.group_id, asc: s.device_id],
            limit: ^limit
          )
        )

      {:ok, rows}
    end)
  end

  @doc """
  Links `group_id` to an existing owned still.fail station `(tenant_id,
  source_group_id, device_id)` in the same tenant without minting a second
  connector credential.

  Rejects chained borrowing (`source_group_id` must point to an owned row with
  `source_group_id IS NULL`), cross-tenant links, and self-links. Enforces the
  same per-Group cap (`max`, default #{@max_stations_per_group}) and workspace
  uniqueness; linking the same `(source_group_id, device_id)` again is
  idempotent.
  """
  @spec link_shared(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          keyword()
        ) ::
          {:ok, Station.t()}
          | {:error,
             :same_group
             | :source_not_found
             | :source_not_owned
             | :too_many_stillfail_stations
             | {:workspace_held, String.t() | nil}
             | {:stillfail_directory_unavailable, term()}}
  def link_shared(
        tenant_id,
        group_id,
        source_group_id,
        device_id,
        workspace_id \\ nil,
        opts \\ []
      )

  def link_shared(tenant_id, group_id, group_id, device_id, _workspace_id, _opts)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(device_id),
      do: {:error, :same_group}

  def link_shared(tenant_id, group_id, source_group_id, device_id, workspace_id, opts)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(source_group_id) and
             is_binary(device_id) do
    max = Keyword.get(opts, :max, @max_stations_per_group)
    row_id = link_id(group_id, device_id)

    safe_repo(fn ->
      case Repo.transaction(fn ->
             Repo.query!(
               "SELECT pg_advisory_xact_lock(hashtext('salix_stillfail_group:' || $1))",
               [group_id]
             )

             source =
               case Repo.one(
                      from(s in Station,
                        where:
                          s.tenant_id == ^tenant_id and s.group_id == ^source_group_id and
                            s.device_id == ^device_id,
                        limit: 1,
                        lock: "FOR SHARE"
                      )
                    ) do
                 %Station{source_group_id: nil} = owned -> owned
                 %Station{} -> Repo.rollback(:source_not_owned)
                 nil -> Repo.rollback(:source_not_found)
               end

             case Repo.one(
                    from(s in Station,
                      where:
                        s.tenant_id == ^tenant_id and s.group_id == ^group_id and
                          s.device_id == ^device_id,
                      limit: 1
                    )
                  ) do
               %Station{source_group_id: ^source_group_id} = existing ->
                 existing

               %Station{} ->
                 Repo.rollback(:too_many_stillfail_stations)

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
                   ws =
                     normalize_workspace(workspace_id) || normalize_workspace(source.workspace_id)

                   if is_binary(ws) do
                     case Repo.one(
                            from(s in Station,
                              where:
                                s.tenant_id == ^tenant_id and s.group_id == ^group_id and
                                  s.workspace_id == ^ws and s.device_id != ^device_id,
                              limit: 1,
                              select: s.device_id
                            )
                          ) do
                       nil -> :ok
                       holder -> Repo.rollback({:workspace_held, holder})
                     end
                   end

                   now = SystemsClock.timestamp(:utc_datetime_usec)

                   Repo.insert_all(
                     Station,
                     [
                       %{
                         id: row_id,
                         tenant_id: tenant_id,
                         group_id: group_id,
                         device_id: device_id,
                         source_group_id: source_group_id,
                         workspace_id: ws,
                         inserted_at: now,
                         updated_at: now
                       }
                     ],
                     on_conflict: :nothing,
                     conflict_target: [:id]
                   )

                   case Repo.get(Station, row_id) do
                     %Station{
                       tenant_id: ^tenant_id,
                       group_id: ^group_id,
                       source_group_id: ^source_group_id
                     } = created ->
                       created

                     _ ->
                       Repo.rollback(:too_many_stillfail_stations)
                   end
                 end
             end
           end) do
        {:ok, %Station{} = station} ->
          notify_group_linked(group_id)
          {:ok, station}

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  @doc """
  Resolves the owning `group_id` for `(tenant_id, group_id, device_id)`:
  returns `{:ok, source_group_id || group_id}` when present in the directory,
  or `:error` when absent or unreadable.
  """
  @spec owner_group(String.t(), String.t(), String.t()) :: {:ok, String.t()} | :error
  def owner_group(tenant_id, group_id, device_id)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(device_id) and
             device_id != "" do
    case Repo.one(
           from(s in Station,
             where:
               s.tenant_id == ^tenant_id and s.group_id == ^group_id and s.device_id == ^device_id,
             limit: 1,
             select: {s.group_id, s.source_group_id}
           )
         ) do
      {^group_id, nil} -> {:ok, group_id}
      {^group_id, source} when is_binary(source) -> {:ok, source}
      _ -> :error
    end
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  def owner_group(_tenant_id, _group_id, _device_id), do: :error

  @doc """
  Whether `(tenant_id, task_group_id)` holds a shared link to `device_id` owned
  by `owner_group_id` in the same tenant.
  """
  @spec linked_device?(String.t(), String.t(), String.t(), String.t()) :: boolean()
  def linked_device?(tenant_id, task_group_id, device_id, owner_group_id)
      when is_binary(tenant_id) and is_binary(task_group_id) and is_binary(device_id) and
             is_binary(owner_group_id) and device_id != "" and owner_group_id != "" do
    Repo.exists?(
      from(s in Station,
        where:
          s.tenant_id == ^tenant_id and s.group_id == ^task_group_id and
            s.device_id == ^device_id and s.source_group_id == ^owner_group_id
      )
    )
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def linked_device?(_tenant_id, _task_group_id, _device_id, _owner_group_id), do: false

  @doc """
  Bounded list of borrowing `group_id`s linked to `(tenant_id, owner_group_id,
  device_id)`.
  """
  @spec linked_groups(String.t(), String.t(), String.t(), keyword()) :: [String.t()]
  def linked_groups(tenant_id, owner_group_id, device_id, opts \\ [])
      when is_binary(tenant_id) and is_binary(owner_group_id) and is_binary(device_id) and
             device_id != "" do
    limit =
      opts
      |> Keyword.get(:limit, @max_linked_groups)
      |> min(@max_linked_groups)
      |> max(1)

    Repo.all(
      from(s in Station,
        where:
          s.tenant_id == ^tenant_id and s.source_group_id == ^owner_group_id and
            s.device_id == ^device_id,
        order_by: [asc: s.group_id],
        limit: ^limit,
        select: s.group_id
      )
    )
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  @doc """
  Returns all borrowing `group_id`s linked to `(tenant_id, owner_group_id,
  device_id)` using keyset cursor pagination (`group_id > after_group_id`) so
  large shared deployments are never truncated at 500 groups.
  """
  @spec all_linked_groups(String.t(), String.t(), String.t(), keyword()) :: [String.t()]
  def all_linked_groups(tenant_id, owner_group_id, device_id, opts \\ [])
      when is_binary(tenant_id) and is_binary(owner_group_id) and is_binary(device_id) and
             device_id != "" do
    page_size =
      opts
      |> Keyword.get(:page_size, @max_linked_groups)
      |> min(@max_linked_groups)
      |> max(1)

    paginate_linked_groups(tenant_id, owner_group_id, device_id, nil, page_size, [])
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  defp paginate_linked_groups(tenant_id, owner_group_id, device_id, after_group_id, page_size, acc) do
    base =
      from(s in Station,
        where:
          s.tenant_id == ^tenant_id and s.source_group_id == ^owner_group_id and
            s.device_id == ^device_id,
        order_by: [asc: s.group_id],
        limit: ^page_size,
        select: s.group_id
      )

    query =
      if is_binary(after_group_id),
        do: where(base, [s], s.group_id > ^after_group_id),
        else: base

    page = Repo.all(query)
    next_acc = acc ++ page

    if length(page) < page_size do
      next_acc
    else
      paginate_linked_groups(
        tenant_id,
        owner_group_id,
        device_id,
        List.last(page),
        page_size,
        next_acc
      )
    end
  end

  @doc "Locks a still.fail station's record (inside the caller's transaction)."
  def lock(id) when is_binary(id),
    do: Repo.one(from(s in Station, where: s.id == ^id, lock: "FOR UPDATE"))

  @doc """
  Whether `device_id` is recorded as a still.fail station (owned or linked) of
  `group_id`. False when the directory cannot be read.
  """
  @spec stillfail_device?(term(), term()) :: boolean()
  def stillfail_device?(group_id, device_id)
      when is_binary(group_id) and is_binary(device_id) and device_id != "" do
    case safe_repo(fn ->
           {:ok,
            Repo.exists?(
              from(s in Station, where: s.group_id == ^group_id and s.device_id == ^device_id)
            )}
         end) do
      {:ok, exists?} -> exists?
      {:error, _reason} -> false
    end
  end

  def stillfail_device?(_group_id, _device_id), do: false

  @doc """
  The ids among `device_ids` recorded as still.fail stations (owned or linked)
  of `group_id`, read with one query.
  """
  @spec stillfail_device_ids(term(), term()) ::
          {:ok, MapSet.t(String.t())} | {:error, {:stillfail_directory_unavailable, term()}}
  def stillfail_device_ids(group_id, device_ids)
      when is_binary(group_id) and group_id != "" and is_list(device_ids) do
    case device_ids |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.uniq() do
      [] ->
        {:ok, MapSet.new()}

      ids ->
        safe_repo(fn ->
          {:ok,
           from(s in Station,
             where: s.group_id == ^group_id and s.device_id in ^ids,
             select: s.device_id,
             distinct: true
           )
           |> Repo.all()
           |> MapSet.new()}
        end)
    end
  end

  def stillfail_device_ids(_group_id, _device_ids), do: {:ok, MapSet.new()}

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
           where:
             s.tenant_id == ^tenant_id and s.group_id == ^group_id and s.device_id == ^device_id
         )
       )}
    end)
  end

  def stillfail_device?(_tenant_id, _group_id, _device_id), do: {:ok, false}

  @doc """
  Fetches the directory row for `(tenant_id, group_id, device_id)` (owned or shared).
  """
  @spec get_in_group(String.t(), String.t(), String.t()) ::
          {:ok, Station.t() | nil} | {:error, {:stillfail_directory_unavailable, term()}}
  def get_in_group(tenant_id, group_id, device_id)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(device_id) do
    safe_repo(fn ->
      {:ok,
       Repo.one(
         from(s in Station,
           where:
             s.tenant_id == ^tenant_id and s.group_id == ^group_id and s.device_id == ^device_id,
           limit: 1
         )
       )}
    end)
  end

  @doc """
  Removes `(tenant_id, group_id, device_id)` from the directory:
    * for a shared link row (`source_group_id != nil`), deletes only the link
      row and returns `{:ok, :unlinked}` (the caller must NOT delete the owner's
      Device);
    * for an owned row (`source_group_id == nil`), cascades deletion of all
      shared links pointing to `(tenant_id, group_id, device_id)` along with
      its index rows in one transaction, returning `{:ok, :removed}`.
  """
  @spec remove_in_group(String.t(), String.t(), String.t()) ::
          {:ok, :unlinked | :removed}
          | {:error, :not_found}
          | {:error, {:stillfail_directory_unavailable, term()}}
  def remove_in_group(tenant_id, group_id, device_id)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(device_id) do
    safe_repo(fn ->
      case Repo.transaction(fn ->
             case Repo.one(
                    from(s in Station,
                      where:
                        s.tenant_id == ^tenant_id and s.group_id == ^group_id and
                          s.device_id == ^device_id,
                      limit: 1,
                      lock: "FOR UPDATE"
                    )
                  ) do
               nil ->
                 Repo.rollback(:not_found)

               %Station{id: row_id, source_group_id: source} when is_binary(source) ->
                 Repo.delete_all(from(s in Station, where: s.id == ^row_id))
                 {:unlinked, [group_id]}

               %Station{id: row_id, source_group_id: nil} ->
                 borrowing_groups =
                   Repo.all(
                     from(s in Station,
                       where:
                         s.tenant_id == ^tenant_id and s.source_group_id == ^group_id and
                           s.device_id == ^device_id,
                       select: s.group_id
                     )
                   )

                 Repo.delete_all(
                   from(s in Station,
                     where:
                       s.tenant_id == ^tenant_id and s.source_group_id == ^group_id and
                         s.device_id == ^device_id
                   )
                 )

                 Repo.delete_all(from(r in StationStatsIndex.Row, where: r.station_id == ^row_id))
                 Repo.delete_all(from(r in StationTaskIndex.Row, where: r.station_id == ^row_id))
                 Repo.delete_all(from(s in Station, where: s.id == ^row_id))
                 {:removed, Enum.uniq([group_id | borrowing_groups])}
             end
           end) do
        {:ok, {outcome, affected_groups}} ->
          notify_groups_removed(affected_groups)
          {:ok, outcome}

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  @doc """
  Removes an owned still.fail device's record, cascades deletion of any shared
  links pointing to it, and clears its Stats index and Task index rows.
  Notifies registered removal observers for every affected Group (owner +
  borrowing Groups) after commit.
  """
  def remove(device_id) when is_binary(device_id) do
    id = id(device_id)

    {:ok, affected_groups} =
      Repo.transaction(fn ->
        affected =
          case Repo.one(from(s in Station, where: s.id == ^id, lock: "FOR UPDATE")) do
            %Station{tenant_id: tenant_id, group_id: owner_group, source_group_id: nil} ->
              borrowing_groups =
                Repo.all(
                  from(s in Station,
                    where:
                      s.tenant_id == ^tenant_id and s.source_group_id == ^owner_group and
                        s.device_id == ^device_id,
                    select: s.group_id
                  )
                )

              Repo.delete_all(
                from(s in Station,
                  where:
                    s.tenant_id == ^tenant_id and s.source_group_id == ^owner_group and
                      s.device_id == ^device_id
                )
              )

              Enum.uniq([owner_group | borrowing_groups])

            %Station{group_id: gid} when is_binary(gid) ->
              [gid]

            _ ->
              []
          end

        Repo.delete_all(from(r in StationStatsIndex.Row, where: r.station_id == ^id))
        Repo.delete_all(from(r in StationTaskIndex.Row, where: r.station_id == ^id))
        Repo.delete_all(from(s in Station, where: s.id == ^id))
        affected
      end)

    notify_groups_removed(affected_groups)
    :ok
  end

  @doc """
  Registers `module` so `module.stillfail_stations_removed(group_ids)` is called
  after `remove/1` or `remove_in_group/3` commits (covering owner and cascaded
  borrowing Groups).
  """
  @spec observe_removals(module()) :: :ok
  def observe_removals(module) when is_atom(module) do
    observers = SystemsRuntime.get_env(:salix_store, :stillfail_removal_observers, [])

    SystemsRuntime.put_env(
      :salix_store,
      :stillfail_removal_observers,
      Enum.uniq([module | observers])
    )
  end

  @doc """
  Registers `module` so `module.stillfail_station_linked(group_id)` is called
  after `link_shared/6` commits a borrowing Group link.
  """
  @spec observe_links(module()) :: :ok
  def observe_links(module) when is_atom(module) do
    observers = SystemsRuntime.get_env(:salix_store, :stillfail_link_observers, [])

    SystemsRuntime.put_env(
      :salix_store,
      :stillfail_link_observers,
      Enum.uniq([module | observers])
    )
  end

  defp notify_group_linked(group_id) when is_binary(group_id) and group_id != "" do
    for observer <- SystemsRuntime.get_env(:salix_store, :stillfail_link_observers, []) do
      if is_atom(observer) and Code.ensure_loaded?(observer) and
           function_exported?(observer, :stillfail_station_linked, 1) do
        try do
          observer.stillfail_station_linked(group_id)
        rescue
          _ -> :ok
        catch
          _, _ -> :ok
        end
      end
    end

    :ok
  end

  defp notify_group_linked(_), do: :ok

  defp notify_groups_removed([]), do: :ok

  defp notify_groups_removed(group_ids) when is_list(group_ids) do
    SystemsRuntime.get_env(:salix_store, :stillfail_removal_observers, [])
    |> Enum.each(fn mod ->
      try do
        _ = mod.stillfail_stations_removed(group_ids)
      rescue
        _ -> :ok
      end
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
