defmodule SalixStore.Stations do
  @moduledoc """
  The station roster Salix keeps as the stations' control plane: the
  Comma stations of each Group (docs/architecture/DOMAIN_CONCEPTS.md,
  "Station"), keyed by `(tenant_id, group_id)`. A Salix Group is the
  workspace: every station, on someone's machine (`device`) or on the Group's
  Cloud VM (`cloud_vm`), is a station of its Group. The id that workspace
  goes by on the wire is kept per Group (`SalixStore.Stations.Workspaces`).

  It holds no membership logic: who may enroll, rename or remove is decided
  by the caller, through the product's `SalixStore.StationMembers`, and so is
  whether a Group's workspace is in use: a station is served only while it is
  (`active_station/1`). A Group holds at most 64
  non-removed stations. A station is in one Group at a time: admitting it to
  another Group moves it there. Removing a station or moving it deletes the
  Task index it sent (`SalixStore.StationTaskIndex`). The credential keys and
  revocations stations are told live in `SalixStore.Stations.SigningKeys` and
  `SalixStore.Stations.Revocations`.

  This module only stores. Telling connected stations about a change
  (`SalixStore.Stations.Events`) belongs to the caller, from the facts each
  write returns.
  """

  import Ecto.Query

  alias SalixStore.{Repo, StationMembers, StationStatsIndex, StationTaskIndex}
  alias SalixStore.Stations.{Credential, Revocations, SigningKeys, Station, Workspaces}

  @max_stations 64

  @doc "How many non-removed stations a Group holds at most."
  def max_stations, do: @max_stations

  @doc "Whether `value` is a station id: a hex Ed25519 public key."
  def valid_id?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)

  # ── roster ──────────────────────────────────────────────────────────────

  @doc "Non-removed stations of a Group in enrollment order."
  def roster(tenant_id, group_id) when is_binary(tenant_id) and is_binary(group_id) do
    Repo.all(
      from(s in in_group(tenant_id, group_id),
        order_by: [asc: s.enrolled_at, asc: s.id],
        limit: ^@max_stations
      )
    )
  end

  @doc "The peers a station of the Group is told (presence `peers`)."
  def peers(tenant_id, group_id) do
    Repo.all(
      from(s in in_group(tenant_id, group_id),
        order_by: [asc: s.enrolled_at, asc: s.id],
        limit: ^@max_stations,
        select: %{"id" => s.id, "name" => s.name, "version" => s.version}
      )
    )
  end

  @doc """
  An enrolled, non-removed station of a Group whose workspace is in use, as
  the product that owns the Group answers
  (`SalixStore.StationMembers.workspace_active?/2`). A station of a suspended,
  deleted or archived workspace is answered as a removed one.
  """
  def active_station(station_id) do
    with true <- valid_id?(station_id),
         %Station{} = station <-
           Repo.one(from(s in Station, where: s.id == ^station_id and is_nil(s.removed_at))),
         true <- StationMembers.workspace_active?(station.tenant_id, station.group_id) do
      {:ok, station}
    else
      _ -> {:error, :station_removed}
    end
  end

  @doc """
  Reads the persistent `salix_stations` row for `station_id` directly, without
  filtering on `removed_at` or `StationMembers.workspace_active?/2`. Distinguishes
  a genuinely removed or moved station from a temporarily deactivated project or
  organization workspace.
  """
  def get_roster_row(station_id) do
    with true <- valid_id?(station_id),
         %Station{} = station <- Repo.get(Station, station_id) do
      {:ok, station}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Whether `station_id` has ever been enrolled in `salix_stations` (active or
  removed). Distinguishes unenrolled personal desktop computers from removed
  enrolled stations.
  """
  def enrolled_station?(station_id) do
    valid_id?(station_id) and
      Repo.exists?(from(s in Station, where: s.id == ^station_id))
  end

  @doc """
  `:ok` when the Group has room for one more station, not counting
  `station_id` (a station already there takes no new room).
  """
  def room_for(tenant_id, group_id, station_id \\ nil) do
    query = in_group(tenant_id, group_id)
    query = if station_id, do: from(s in query, where: s.id != ^station_id), else: query

    if Repo.aggregate(query, :count) < @max_stations,
      do: :ok,
      else: {:error, :too_many_stations}
  end

  # ── admission ───────────────────────────────────────────────────────────

  @doc """
  Admits an enrolled device station to the Group, once its enrollment token
  is consumed: a station already in the Group keeps its
  row and only takes the reported version; otherwise it takes room in the
  Group and starts afresh, moved out of the Group it was in.

  `attrs`: `:name` (default "Station"), `:version`, `:enrolled_by` (the
  product user id). Answers `{:ok, station, moved_from}`, `moved_from` being
  `{tenant_id, group_id}` of the Group it left, else nil.
  """
  def admit(tenant_id, group_id, station_id, attrs \\ %{}) do
    with true <- valid_id?(station_id) || {:error, :invalid_request},
         {:ok, name} <- name(Map.get(attrs, :name)) do
      version = version(Map.get(attrs, :version))
      on_admit = Map.get(attrs, :on_admit)

      Repo.transaction(fn ->
        existing = lock(station_id)
        now = SystemsClock.utc_now()

        {row, moved_from} =
          if in_group?(existing, tenant_id, group_id) do
            enrolled_at = monotonic_enrolled_at(existing, now)

            {:ok, row} =
              Repo.update(
                Ecto.Changeset.change(existing,
                  version: version || existing.version,
                  enrolled_at: enrolled_at
                )
              )

            {row, nil}
          else
            room!(tenant_id, group_id, station_id)

            moved_from =
              if existing && is_nil(existing.removed_at),
                do: {existing.tenant_id, existing.group_id}

            if existing do
              StationTaskIndex.delete_station(station_id)
              StationStatsIndex.delete_station(station_id)
            end

            enrolled_at = monotonic_enrolled_at(existing, now)

            row =
              write(existing, station_id, %{
                tenant_id: tenant_id,
                group_id: group_id,
                name: name,
                version: version,
                kind: "device",
                enrolled_by: Map.get(attrs, :enrolled_by),
                enrolled_at: enrolled_at,
                removed_at: nil,
                last_seen_at: nil,
                index_epoch: nil,
                index_through: nil
              })

            {row, moved_from}
          end

        case on_admit do
          fun when is_function(fun, 2) ->
            enroll_xid = current_enroll_xact_id!()

            case fun.(row, enroll_xid) do
              {:ok, callback_result} -> {:with_callback, row, moved_from, callback_result}
              {:error, reason} -> Repo.rollback(reason)
            end

          fun when is_function(fun, 1) ->
            if match?(%DateTime{}, row.enrolled_at) do
              acquire_enroll_xact_lock!(
                station_id,
                DateTime.to_unix(row.enrolled_at, :microsecond)
              )
            end

            case fun.(row) do
              {:ok, callback_result} -> {:with_callback, row, moved_from, callback_result}
              {:error, reason} -> Repo.rollback(reason)
            end

          _ ->
            {row, moved_from}
        end
      end)
      |> case do
        {:ok, {:with_callback, row, moved_from, callback_result}} ->
          {:ok, row, moved_from, callback_result}

        {:ok, {row, moved_from}} ->
          {:ok, row, moved_from}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Places the station of the Group's Cloud VM: no enrollment token, so
  `enrolled_by` is nil. A key placed in another Group is refused
  (`:station_elsewhere`) and never moved. When the VM's key changed, the
  Group's previous Cloud VM station (`previous_station_id`) is removed.
  Answers `{:ok, station, replaced}`, `replaced` being the removed station's
  id, else nil.
  """
  def place_cloud_station(tenant_id, group_id, station_id, previous_station_id, version) do
    with true <- valid_id?(station_id) || {:error, :invalid_request} do
      version = version(version)

      Repo.transaction(fn ->
        existing = lock(station_id)
        now = SystemsClock.utc_now()

        if existing && is_nil(existing.removed_at) &&
             not in_group?(existing, tenant_id, group_id),
           do: Repo.rollback(:station_elsewhere)

        replaced =
          remove_replaced_cloud_station(tenant_id, group_id, station_id, previous_station_id, now)

        row =
          if existing && is_nil(existing.removed_at) do
            Repo.update!(Ecto.Changeset.change(existing, version: version || existing.version))
          else
            room!(tenant_id, group_id, station_id)

            write(existing, station_id, %{
              tenant_id: tenant_id,
              group_id: group_id,
              name: "Cloud VM",
              version: version,
              kind: "cloud_vm",
              enrolled_by: nil,
              enrolled_at: now,
              removed_at: nil,
              last_seen_at: nil,
              index_epoch: nil,
              index_through: nil
            })
          end

        {row, replaced}
      end)
      |> case do
        {:ok, {row, replaced}} -> {:ok, row, replaced}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # Only a station the control plane placed in this Group is replaced.
  defp remove_replaced_cloud_station(tenant_id, group_id, station_id, previous_station_id, now)
       when is_binary(previous_station_id) and previous_station_id != station_id do
    case Repo.update_all(
           from(s in in_group(tenant_id, group_id),
             where: s.id == ^previous_station_id and s.kind == "cloud_vm"
           ),
           set: [removed_at: now, updated_at: now]
         ) do
      {1, _} ->
        StationTaskIndex.delete_station(previous_station_id)
        StationStatsIndex.delete_station(previous_station_id)
        previous_station_id

      {0, _} ->
        nil
    end
  end

  defp remove_replaced_cloud_station(_tenant_id, _group_id, _station_id, _previous, _now),
    do: nil

  # ── changes ─────────────────────────────────────────────────────────────

  @doc "Renames a non-removed station of the Group."
  def rename(tenant_id, group_id, station_id, name) do
    with {:ok, name} <- clean_name(name),
         {1, [station]} <-
           Repo.update_all(
             from(s in in_group(tenant_id, group_id), where: s.id == ^station_id, select: s),
             set: [name: name, updated_at: SystemsClock.timestamp(:utc_datetime_usec)]
           ) do
      {:ok, station}
    else
      {0, _} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  @doc """
  Removes a control-plane Cloud VM station (`kind == "cloud_vm"`) of the Group.
  Idempotent: a missing, already-removed, or enrolled device station returns
  `:not_found` without changing it.
  """
  def remove_cloud_station(tenant_id, group_id, station_id)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(station_id) do
    now = SystemsClock.utc_now()

    Repo.transaction(fn ->
      case Repo.update_all(
             from(s in in_group(tenant_id, group_id),
               where: s.id == ^station_id and s.kind == "cloud_vm"
             ),
             set: [removed_at: now, updated_at: now]
           ) do
        {1, _} ->
          StationTaskIndex.delete_station(station_id)
          StationStatsIndex.delete_station(station_id)
          :removed

        {0, _} ->
          :not_found
      end
    end)
    |> case do
      {:ok, result} -> result
      {:error, _reason} -> :not_found
    end
  end

  def remove_cloud_station(_tenant_id, _group_id, _station_id), do: :not_found

  @doc """
  Removes a station of the Group: its signed requests answer
  `station_removed`, and the Task and Stats indexes it sent are deleted.
  """
  def remove(tenant_id, group_id, station_id) do
    case remove_returning_enrolled_at(tenant_id, group_id, station_id) do
      {:ok, _enrolled_at_us} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Live roster check for Station-enrolled Connector credentials.
  Returns `true` only when `station_id` is still active (`removed_at == nil`)
  in `(tenant_id, group_id)` and `enrolled_at_us` is a positive integer matching
  the exact enrollment generation (`enrolled_at` in unix microseconds).
  """
  @spec active_enrollment?(String.t(), String.t(), String.t(), integer() | nil) :: boolean()
  def active_enrollment?(tenant_id, group_id, station_id, enrolled_at_us)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(station_id) and
             is_integer(enrolled_at_us) and enrolled_at_us > 0 do
    case Repo.get(Station, station_id) do
      %Station{
        tenant_id: ^tenant_id,
        group_id: ^group_id,
        removed_at: nil,
        enrolled_at: %DateTime{} = ea
      } ->
        DateTime.to_unix(ea, :microsecond) == enrolled_at_us

      _ ->
        false
    end
  end

  def active_enrollment?(_tenant_id, _group_id, _station_id, _enrolled_at_us), do: false

  @doc """
  Removes `station_id` from `(tenant_id, group_id)` and returns the removed
  enrollment's `enrolled_at` unix-microsecond generation so caller cleanup
  only fences that enrollment and never revokes a concurrent re-enrollment.
  """
  def remove_returning_enrolled_at(
        tenant_id,
        group_id,
        station_id,
        expected_enrolled_at_us \\ nil
      ) do
    now = SystemsClock.utc_now()

    Repo.transaction(fn ->
      base =
        from(s in in_group(tenant_id, group_id),
          where: s.id == ^station_id,
          select: s.enrolled_at
        )

      query =
        case expected_enrolled_at_us do
          us when is_integer(us) and us > 0 ->
            expected_dt = DateTime.from_unix!(us, :microsecond)
            from(s in base, where: s.enrolled_at == ^expected_dt)

          nil ->
            base
        end

      case Repo.update_all(query, set: [removed_at: now, updated_at: now]) do
        {1, [enrolled_at]} ->
          StationTaskIndex.delete_station(station_id)
          StationStatsIndex.delete_station(station_id)

          if match?(%DateTime{}, enrolled_at), do: DateTime.to_unix(enrolled_at, :microsecond)

        {0, _} ->
          Repo.rollback(:not_found)
      end
    end)
    |> case do
      {:ok, enrolled_at_us} ->
        {:ok, enrolled_at_us}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp monotonic_enrolled_at(
         %Station{enrolled_at: %DateTime{} = prev, inserted_at: inserted_at},
         %DateTime{} = now
       ) do
    floor =
      if match?(%DateTime{}, inserted_at) and DateTime.compare(inserted_at, prev) == :gt,
        do: inserted_at,
        else: prev

    if DateTime.compare(now, floor) == :gt,
      do: now,
      else: DateTime.add(floor, 1, :microsecond)
  end

  defp monotonic_enrolled_at(_existing, %DateTime{} = now), do: now

  @doc """
  Anonymizes every station tombstone row in `(tenant_id, group_id)` during
  personal account deletion while keeping the row itself so `enrolled_station?/1`
  never fails open as an unenrolled desktop station. Deletes Task/Stats indexes,
  workspace projections, and broadcasts `station_removed` for each station.
  `salix_station_revocations` rows are intentionally preserved for their 31-day
  offline credential revocation window.
  """
  @spec anonymize_group_tombstones(String.t(), String.t()) :: :ok | {:error, term()}
  def anonymize_group_tombstones(tenant_id, group_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    now = SystemsClock.utc_now()

    result =
      Repo.transaction(fn ->
        station_ids =
          Repo.all(
            from(s in "salix_stations",
              where: s.tenant_id == ^tenant_id and s.group_id == ^group_id,
              select: s.id
            )
          )

        if station_ids != [] do
          Repo.query!(
            """
            UPDATE salix_stations
            SET name = 'Removed Station',
                version = NULL,
                enrolled_by = NULL,
                last_seen_at = NULL,
                index_epoch = NULL,
                index_through = NULL,
                stats_epoch = NULL,
                stats_through = NULL,
                stats_row_count = NULL,
                removed_at = COALESCE(removed_at, $3),
                updated_at = $3
            WHERE tenant_id = $1 AND group_id = $2
            """,
            [tenant_id, group_id, now]
          )

          Enum.each(station_ids, fn station_id ->
            StationTaskIndex.delete_station(station_id)
            StationStatsIndex.delete_station(station_id)
          end)
        end

        Repo.query!(
          "DELETE FROM salix_station_workspaces WHERE tenant_id = $1 AND group_id = $2",
          [tenant_id, group_id]
        )

        Repo.query!(
          "DELETE FROM station_device_lookup WHERE tenant_id = $1 AND group_id = $2",
          [tenant_id, group_id]
        )

        Repo.query!(
          "DELETE FROM station_task_sessions WHERE tenant_id = $1 AND group_id = $2",
          [tenant_id, group_id]
        )

        station_ids
      end)

    case result do
      {:ok, station_ids} ->
        Enum.each(station_ids, &SalixStore.Stations.Events.station_removed/1)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  def anonymize_group_tombstones(_tenant_id, _group_id), do: :ok

  # ── presence ────────────────────────────────────────────────────────────

  @doc """
  The presence `state` frame of a station, read from the owner rows. Its
  `workspace` is the id its Group's stations are told and `workspace_was` the
  ids they were told before (`SalixStore.Stations.Workspaces`);
  `workspace_name` is the name the product that owns the Group gives it
  (`SalixStore.StationMembers`); then its Group's peers, the keys credentials
  are verified with and the Group's revocations. `extra` carries what the
  serving product adds (origin, relay URLs, gateway keys).
  """
  def presence_state(station_id, extra \\ %{}) do
    with {:ok, station} <- active_station(station_id),
         {:ok, _signer} <- SigningKeys.signer() do
      frame =
        extra
        |> Map.merge(workspace(station))
        |> Map.merge(%{
          "type" => "state",
          "name" => station.name,
          "peers" => peers(station.tenant_id, station.group_id),
          "grant_keys" => SigningKeys.grant_keys(),
          "revocations" => Revocations.list(station.tenant_id, station.group_id)
        })

      {:ok, frame, station}
    end
  end

  @doc """
  What a station is told when it is admitted to its Group (the enroll
  answer): its workspace as in the `state` frame, and the keys member
  credentials are verified with. A signer is made first, so the station pins
  a key set that can sign.
  """
  def placement(%Station{} = station) do
    with {:ok, _signer} <- SigningKeys.signer() do
      {:ok,
       Map.merge(workspace(station), %{
         "name" => station.name,
         "station" => station.id,
         "grant_keys" => SigningKeys.grant_keys()
       })}
    end
  end

  @doc """
  What a device's own station is told of a Group it runs in (the Connector
  run's `relay_register`, `SalixWeb.StationPlace`): the workspace ids a member
  credential may name, the keys it is verified with and the Group's
  revocations. A device's station has no roster row: a key has one row, in one
  Group, and a desktop runs in several, so this reads the Group alone.
  """
  def device_mesh(tenant_id, group_id) when is_binary(tenant_id) and is_binary(group_id) do
    with {:ok, _signer} <- SigningKeys.signer() do
      told = Workspaces.told(tenant_id, group_id)

      {:ok,
       %{
         "workspace" => told.id,
         "workspace_was" => told.was,
         "grant_keys" => SigningKeys.grant_keys(),
         "revocations" => Revocations.list(tenant_id, group_id)
       }}
    end
  end

  # The workspace a station is told it is in: the one place the wire's
  # `workspace` comes from.
  defp workspace(%Station{tenant_id: tenant_id, group_id: group_id}) do
    told = Workspaces.told(tenant_id, group_id)

    %{
      "workspace" => told.id,
      "workspace_was" => told.was,
      "workspace_name" => StationMembers.workspace_name(tenant_id, group_id)
    }
  end

  @doc "The workspace id the Group's stations are told now (`SalixStore.Stations.Workspaces`)."
  def workspace_id(tenant_id, group_id), do: Workspaces.told(tenant_id, group_id).id

  # ── members ─────────────────────────────────────────────────────────────

  @doc """
  A member credential for one client device (contract §4), for a user the
  product that owns the Group gives a role in it (`SalixStore.StationMembers`);
  `{:error, :not_found}` for anyone else. Its `ws` is the workspace id the
  Group's stations are told. `user`
  has `"id"`, `"email"` and `"name"`; `session` has the `"id"` and
  `"expires_at"` (unix seconds) of the product session that asks, so the
  credential ends with that session and a revoked session takes it back.
  """
  def issue_credential(tenant_id, group_id, user, device, session)
      when is_map(user) and is_map(session) do
    StationMembers.with_credential_lock(group_id, fn ->
      case Repo.transaction(fn ->
             Revocations.lock_group_lifecycle!(Repo, group_id)

             with {:ok, role} <- member_role(tenant_id, group_id, user["id"]),
                  true <- valid_id?(device) || {:error, :invalid_device} do
               now = SystemsClock.system_time(:second)

               issued_at =
                 case Revocations.max_revoked_at(Repo, group_id, "sub", user["id"]) do
                   max_rev when is_integer(max_rev) and now <= max_rev -> max_rev + 1
                   _ -> now
                 end

               Credential.issue(
                 %{
                   "sub" => user["id"],
                   "email" => user["email"],
                   "name" => user["name"] || "",
                   "ws" => workspace_id(tenant_id, group_id),
                   "role" => role,
                   "device" => device,
                   "sid" => session["id"]
                 },
                 session["expires_at"],
                 issued_at
               )
             end
           end) do
        {:ok, result} -> result
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  defp member_role(tenant_id, group_id, user_id) do
    case StationMembers.role(tenant_id, group_id, user_id) do
      {:ok, role} -> {:ok, role}
      :none -> {:error, :not_found}
    end
  end

  @doc "A presence socket opened: last seen now, and the version it reports."
  def connected(station_id, version) do
    now = SystemsClock.utc_now()

    query =
      from(s in Station,
        where: s.id == ^station_id,
        update: [
          set: [
            last_seen_at:
              fragment(
                "GREATEST(COALESCE(? + interval '1 microsecond', ?), ?)",
                s.last_seen_at,
                ^now,
                ^now
              ),
            updated_at:
              fragment(
                "GREATEST(COALESCE(? + interval '1 microsecond', ?), ?)",
                s.updated_at,
                ^now,
                ^now
              )
          ]
        ]
      )

    query =
      if v = version(version),
        do: update(query, set: [version: ^v]),
        else: query

    Repo.update_all(query, [])
    :ok
  end

  @doc """
  Authoritatively reports whether an enrollment attempt `(station_id, enrolled_at_us, enroll_xid)`
  is `:in_flight`, `:committed`, or `:uncommitted`.

  When `enroll_xid` (a PostgreSQL 64-bit transaction id from `pg_current_xact_id()`) is provided,
  `pg_xact_status($1::xid8)` queries PostgreSQL's own commit log (CLOG) directly—distinguishing
  concurrent in-flight attempts, committed attempts, and aborted attempts independently of wall
  clock skew or subsequent re-enrollments. Falls back to the row timestamp only if the xid is
  ancient beyond CLOG retention (`NULL`), or to the transaction-scoped advisory lock when called
  without an `enroll_xid`.
  """
  @spec enroll_attempt_status(String.t(), integer(), String.t() | nil) ::
          {:ok, :in_flight | :committed | :uncommitted} | {:error, term()}
  def enroll_attempt_status(station_id, enrolled_at_us, enroll_xid \\ nil)

  def enroll_attempt_status(station_id, enrolled_at_us, enroll_xid)
      when is_binary(station_id) and is_integer(enrolled_at_us) and enrolled_at_us > 0 do
    if valid_xid_string?(enroll_xid) do
      case Repo.query!("SELECT pg_xact_status(($1::text)::xid8)", [enroll_xid]) do
        %{rows: [["in progress"]]} ->
          {:ok, :in_flight}

        %{rows: [["committed"]]} ->
          {:ok, :committed}

        %{rows: [["aborted"]]} ->
          {:ok, :uncommitted}

        %{rows: [[nil]]} ->
          {:ok, row_enrolled_status(station_id, enrolled_at_us)}
      end
    else
      Repo.transaction(fn ->
        case Repo.query!(
               "SELECT pg_try_advisory_xact_lock(hashtextextended('salix_station_enroll_v1:' || $1 || ':' || $2::text, 0))",
               [station_id, Integer.to_string(enrolled_at_us)]
             ) do
          %{rows: [[false]]} ->
            :in_flight

          %{rows: [[true]]} ->
            row_enrolled_status(station_id, enrolled_at_us)
        end
      end)
    end
  rescue
    err -> {:error, err}
  end

  defp row_enrolled_status(station_id, enrolled_at_us) do
    case Repo.get(Station, station_id) do
      %Station{enrolled_at: %DateTime{} = ea} ->
        if DateTime.to_unix(ea, :microsecond) >= enrolled_at_us,
          do: :committed,
          else: :uncommitted

      nil ->
        :uncommitted
    end
  end

  defp valid_xid_string?(xid) when is_binary(xid) and byte_size(xid) > 0 do
    case Integer.parse(xid) do
      {n, ""} when n > 0 -> true
      _ -> false
    end
  end

  defp valid_xid_string?(_), do: false

  defp current_enroll_xact_id! do
    %{rows: [[xid]]} = Repo.query!("SELECT pg_current_xact_id()::text", [])
    xid
  end

  defp acquire_enroll_xact_lock!(station_id, enrolled_at_us)
       when is_binary(station_id) and is_integer(enrolled_at_us) do
    Repo.query!(
      "SELECT pg_advisory_xact_lock(hashtextextended('salix_station_enroll_v1:' || $1 || ':' || $2::text, 0))",
      [station_id, Integer.to_string(enrolled_at_us)]
    )

    :ok
  end

  @doc "A presence socket closed: last seen now."
  def disconnected(station_id) do
    Repo.update_all(from(s in Station, where: s.id == ^station_id),
      set: [last_seen_at: SystemsClock.utc_now()]
    )

    :ok
  end

  # ── helpers ─────────────────────────────────────────────────────────────

  defp in_group(tenant_id, group_id) do
    from(s in Station,
      where: s.tenant_id == ^tenant_id and s.group_id == ^group_id and is_nil(s.removed_at)
    )
  end

  defp in_group?(%Station{removed_at: nil} = s, tenant_id, group_id),
    do: s.tenant_id == tenant_id and s.group_id == group_id

  defp in_group?(_station, _tenant_id, _group_id), do: false

  defp lock(station_id),
    do: Repo.one(from(s in Station, where: s.id == ^station_id, lock: "FOR UPDATE"))

  defp room!(tenant_id, group_id, station_id) do
    case room_for(tenant_id, group_id, station_id) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp write(nil, station_id, attrs) do
    attrs =
      case Map.get(attrs, :enrolled_at) do
        %DateTime{} = ea ->
          attrs
          |> Map.put_new(:inserted_at, ea)
          |> Map.put_new(:updated_at, ea)

        _ ->
          attrs
      end

    Repo.insert!(struct(Station, Map.put(attrs, :id, station_id)))
  end

  defp write(%Station{} = existing, _station_id, attrs),
    do: Repo.update!(Ecto.Changeset.change(existing, attrs))

  defp name(nil), do: {:ok, "Station"}
  defp name(name), do: clean_name(name)

  defp clean_name(value) when is_binary(value) do
    name = value |> String.trim() |> String.replace(~r/\s+/u, " ")

    if name != "" and String.length(name) <= 80,
      do: {:ok, name},
      else: {:error, :invalid_name}
  end

  defp clean_name(_value), do: {:error, :invalid_name}

  defp version(value) when is_binary(value) and value != "", do: String.slice(value, 0, 40)
  defp version(_value), do: nil
end
