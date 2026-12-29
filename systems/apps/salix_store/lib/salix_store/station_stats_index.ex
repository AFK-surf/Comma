defmodule SalixStore.StationStatsIndex do
  @moduledoc """
  The Stats index a station sends over its Connector run (`stats.index`), as
  its Task index (`SalixStore.StationTaskIndex`): the station's statistics in
  one structure, kept as the station last sent them. A row is one `source`'s
  (`self`: the station's own; `stillfail`: a still.fail station's, connected
  through a Comma connect, `SalixStore.StillfailStations`) `kind`:

    * `usage`: what was spent in one day for one chat, person, account,
      runtime and model: `calls`, `input`, `cacheRead`, `cacheWrite`,
      `output` tokens, `cost` (dollars at list prices, or null);
    * `task`: a chat: its title, state, creator, times and agents;
    * `source`: how an outside source stands on the station (`state`: asking,
      granted, refused, revoked, failed; `at`; `scopes`; `message`).

  The station owns the rows; Salix keeps the latest copy, numbered by revision
  within an epoch (`salix_stations.stats_epoch`, `stats_through`; a still.fail
  station's in `salix_stillfail_stations`), and the
  analysis reads it (`SalixStore.StationStats`). A page carries at most 200
  rows and 64 KiB; a single station holds at most 100,000 rows, and a
  still.fail workspace station (`SalixStore.StillfailStations.Station`) holds
  at most 500,000 rows. When a page would exceed that cap, Salix evicts
  oldest `task` rows beyond the newest 1,000 (`rev`, `key`), then oldest
  `usage` rows (undated first, then `day`, `rev`, `key`), then remaining
  `task` rows, never evicting `source` rows; if `source` rows alone still
  exceed the cap, Salix rolls the page back with `:too_many_rows`. Removing
  the station, or moving it to another Group, deletes its rows.
  """

  import Ecto.Query

  alias SalixStore.{JSON, Repo}
  alias SalixStore.Stations.Station
  alias SalixStore.StillfailStations

  @max_rows 100_000
  @max_stillfail_rows 500_000
  @calibration_margin 2_000
  @keep_recent_tasks 1_000
  @max_page_rows 200
  @max_page_bytes 64 * 1024
  @kinds ~w(usage task source)

  defmodule Row do
    @moduledoc "One row of a station's Stats index as its station last sent it."
    use Ecto.Schema

    @primary_key false
    @timestamps_opts [
      type: :utc_datetime_usec,
      autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
    ]

    schema "salix_station_stats_index" do
      field(:station_id, :string, primary_key: true)
      field(:key, :string, primary_key: true)
      field(:tenant_id, :string)
      field(:group_id, :string)
      field(:device_id, :string)
      field(:source, :string)
      field(:kind, :string)
      field(:day, :string)
      field(:person, :string)
      field(:model, :string)
      field(:calls, :integer, default: 0)
      field(:input, :integer, default: 0)
      field(:cache_read, :integer, default: 0)
      field(:cache_write, :integer, default: 0)
      field(:output, :integer, default: 0)
      field(:cost, :float)
      field(:row, :map)
      field(:rev, :integer)

      timestamps()
    end
  end

  @doc "How many rows one station holds at most."
  def max_rows, do: @max_rows

  @doc "How many rows one still.fail workspace station holds at most."
  def max_stillfail_rows, do: @max_stillfail_rows

  @doc "What Salix holds of a station's Stats index: `%{\"epoch\", \"through\"}`."
  def held(%{stats_epoch: _, stats_through: _} = station),
    do: %{"epoch" => station.stats_epoch, "through" => station.stats_through || 0}

  @doc """
  Applies one page the station sent, for an active station of the run's Group
  (a `SalixStore.Stations.Station`, or a still.fail station's
  `SalixStore.StillfailStations.Station`; the caller checks that), as
  `SalixStore.StationTaskIndex.apply_page/3` does:
  `"epoch"`, `"reset"`, `"since"`, `"through"` and `"rows"`, each row `"key"`,
  `"source"`, `"kind"`, `"rev"` and either `"removed" => true` or `"row"`.
  Answers `{:ok, held}`, also when the page was not applied.
  """
  def apply_page(%kind{id: station_id}, device_id, page)
      when kind in [Station, StillfailStations.Station] and is_map(page) do
    with {:ok, page} <- parse_page(page) do
      Repo.transaction(fn ->
        station = lock_active(kind, station_id) || Repo.rollback(:station_removed)

        if applies?(station, page) do
          if page.reset,
            do: Repo.delete_all(from(r in Row, where: r.station_id == ^station_id))

          {inserted_count, deleted_count} =
            write_rows(station, device_id, new_rows(station, page), page.reset)

          next_row_count =
            maintain_row_limit!(
              station,
              max_rows_for(kind),
              page.reset,
              inserted_count,
              deleted_count
            )

          through =
            if page.reset,
              do: page.through,
              else: max(page.through, station.stats_through || 0)

          station
          |> Ecto.Changeset.change(
            stats_epoch: page.epoch,
            stats_through: through,
            stats_row_count: next_row_count
          )
          |> Repo.update!()
          |> held()
        else
          held(station)
        end
      end)
    end
  end

  def apply_page(_station, _device_id, _page), do: {:error, :invalid_page}

  @doc "Deletes a station's rows and forgets what Salix held (inside the caller's transaction)."
  def delete_station(station_id) when is_binary(station_id) do
    Repo.delete_all(from(r in Row, where: r.station_id == ^station_id))

    Repo.update_all(from(s in Station, where: s.id == ^station_id),
      set: [stats_epoch: nil, stats_through: nil, stats_row_count: nil]
    )

    :ok
  end

  # ── applying ────────────────────────────────────────────────────────────

  defp applies?(_station, %{reset: true}), do: true

  defp applies?(%{stats_epoch: epoch} = station, %{epoch: epoch, since: since})
       when is_binary(epoch),
       do: since <= (station.stats_through || 0)

  defp applies?(_station, _page), do: false

  defp new_rows(_station, %{reset: true, rows: rows}), do: rows

  defp new_rows(%{stats_through: held}, %{rows: rows}),
    do: Enum.filter(rows, &(&1.rev > (held || 0)))

  defp write_rows(_station, _device_id, [], _reset?), do: {0, 0}

  defp write_rows(station, device_id, rows, reset?) do
    {tombstones, live} = Enum.split_with(rows, & &1.removed)

    deleted_count =
      if reset? or tombstones == [] do
        0
      else
        delete_tombstones(station.id, tombstones)
      end

    inserted_count =
      if live == [] do
        0
      else
        upsert_live_rows(station, device_id, live)
      end

    {inserted_count, deleted_count}
  end

  defp delete_tombstones(station_id, tombstones) do
    keys = Enum.map(tombstones, & &1.key)
    revs = Enum.map(tombstones, & &1.rev)

    %{rows: [[deleted]]} =
      Repo.query!(
        """
        WITH deleted AS (
          DELETE FROM salix_station_stats_index AS r
          USING unnest($2::text[], $3::bigint[]) AS t(key, rev)
          WHERE r.station_id = $1 AND r.key = t.key AND r.rev < t.rev
          RETURNING 1
        )
        SELECT count(*)::bigint FROM deleted
        """,
        [station_id, keys, revs]
      )

    deleted
  end

  defp upsert_live_rows(station, device_id, live) do
    now = SystemsClock.timestamp(:utc_datetime_usec)

    payload =
      Enum.map(live, fn row ->
        %{
          "key" => row.key,
          "source" => row.source,
          "kind" => row.kind,
          "day" => row.day,
          "person" => row.person,
          "model" => row.model,
          "calls" => row.calls,
          "input" => row.input,
          "cache_read" => row.cache_read,
          "cache_write" => row.cache_write,
          "output" => row.output,
          "cost" => row.cost,
          "row" => row.row,
          "rev" => row.rev
        }
      end)

    %{rows: [[inserted]]} =
      Repo.query!(
        """
        WITH upserted AS (
          INSERT INTO salix_station_stats_index (
            station_id,
            key,
            tenant_id,
            group_id,
            device_id,
            source,
            kind,
            day,
            person,
            model,
            calls,
            input,
            cache_read,
            cache_write,
            output,
            cost,
            row,
            rev,
            inserted_at,
            updated_at
          )
          SELECT
            $1::text,
            r.key,
            $2::text,
            $3::text,
            $4::text,
            r.source,
            r.kind,
            r.day,
            r.person,
            r.model,
            r.calls,
            r.input,
            r.cache_read,
            r.cache_write,
            r.output,
            r.cost,
            r.row,
            r.rev,
            $5,
            $5
          FROM jsonb_to_recordset($6::jsonb) AS r(
            key text,
            source text,
            kind text,
            day text,
            person text,
            model text,
            calls bigint,
            input bigint,
            cache_read bigint,
            cache_write bigint,
            output bigint,
            cost double precision,
            row jsonb,
            rev bigint
          )
          ON CONFLICT (station_id, key) DO UPDATE
            SET tenant_id = EXCLUDED.tenant_id,
                group_id = EXCLUDED.group_id,
                device_id = EXCLUDED.device_id,
                source = EXCLUDED.source,
                kind = EXCLUDED.kind,
                day = EXCLUDED.day,
                person = EXCLUDED.person,
                model = EXCLUDED.model,
                calls = EXCLUDED.calls,
                input = EXCLUDED.input,
                cache_read = EXCLUDED.cache_read,
                cache_write = EXCLUDED.cache_write,
                output = EXCLUDED.output,
                cost = EXCLUDED.cost,
                row = EXCLUDED.row,
                rev = EXCLUDED.rev,
                updated_at = EXCLUDED.updated_at
            WHERE salix_station_stats_index.rev < EXCLUDED.rev
          RETURNING (xmax = 0) AS inserted
        )
        SELECT count(*) FILTER (WHERE inserted)::bigint FROM upserted
        """,
        [station.id, station.tenant_id, station.group_id, device_id, now, payload]
      )

    inserted
  end

  defp count(station_id),
    do: Repo.aggregate(from(r in Row, where: r.station_id == ^station_id), :count)

  defp max_rows_for(StillfailStations.Station), do: @max_stillfail_rows
  defp max_rows_for(Station), do: @max_rows

  # Maintain the per-station row cap without running an unconditional full
  # station `count(*)` on every page under the `FOR UPDATE` station lock:
  #   * `reset: true` wiped all prior rows, so the new total is `inserted_count`
  #     (bounded by `@max_page_rows` = 200 << cap).
  #   * Pages with no net row growth (empty, tombstones, or pure `DO UPDATE`
  #     backfill pages) cannot cross the cap and only adjust the cached count.
  #   * Incremental pages with net growth update the cached count in O(1) while
  #     comfortably below the cap, and calibrate with exact `count(*)` whenever
  #     the cached count is uninitialized (nil) or within `@calibration_margin`
  #     of the cap.
  defp maintain_row_limit!(_station, _limit, true, inserted_count, _deleted_count),
    do: inserted_count

  defp maintain_row_limit!(station, _limit, false, 0, 0),
    do: station.stats_row_count

  defp maintain_row_limit!(station, _limit, false, inserted_count, deleted_count)
       when inserted_count <= deleted_count do
    case station.stats_row_count do
      held when is_integer(held) -> max(held + inserted_count - deleted_count, 0)
      nil -> nil
    end
  end

  defp maintain_row_limit!(station, limit, false, inserted_count, deleted_count) do
    delta = inserted_count - deleted_count

    case station.stats_row_count do
      held when is_integer(held) and held + delta <= limit - @calibration_margin ->
        held + delta

      _ ->
        total = count(station.id)

        if total > limit do
          deleted = evict_oldest_rows(station.id, total - limit)
          if total - deleted > limit, do: Repo.rollback(:too_many_rows)
          total - deleted
        else
          total
        end
    end
  end

  defp evict_oldest_rows(station_id, excess) when excess > 0 do
    Enum.reduce_while(
      [:excess_tasks, :undated_usage, :dated_usage, :remaining_tasks],
      0,
      fn step, deleted ->
        remaining = excess - deleted

        if remaining <= 0 do
          {:halt, deleted}
        else
          {:cont, deleted + evict_step(step, station_id, remaining)}
        end
      end
    )
  end

  defp evict_step(:excess_tasks, station_id, limit) do
    task_count =
      Repo.aggregate(
        from(r in Row, where: r.station_id == ^station_id and r.kind == "task"),
        :count
      )

    evictable = min(limit, max(task_count - @keep_recent_tasks, 0))

    if evictable > 0 do
      evict_step(:remaining_tasks, station_id, evictable)
    else
      0
    end
  end

  defp evict_step(:undated_usage, station_id, limit) do
    keys =
      from(r in Row,
        where: r.station_id == ^station_id and r.kind == "usage" and is_nil(r.day),
        order_by: [asc_nulls_first: r.day, asc: r.rev, asc: r.key],
        limit: ^limit,
        select: r.key
      )
      |> Repo.all()

    delete_keys(station_id, keys)
  end

  defp evict_step(:dated_usage, station_id, limit) do
    keys =
      from(r in Row,
        where: r.station_id == ^station_id and r.kind == "usage" and not is_nil(r.day),
        order_by: [asc_nulls_first: r.day, asc: r.rev, asc: r.key],
        limit: ^limit,
        select: r.key
      )
      |> Repo.all()

    delete_keys(station_id, keys)
  end

  defp evict_step(:remaining_tasks, station_id, limit) do
    keys =
      from(r in Row,
        where: r.station_id == ^station_id and r.kind == "task",
        order_by: [asc: r.rev, asc: r.key],
        limit: ^limit,
        select: r.key
      )
      |> Repo.all()

    delete_keys(station_id, keys)
  end

  defp delete_keys(_station_id, []), do: 0

  defp delete_keys(station_id, keys) do
    keys
    |> Enum.chunk_every(1_000)
    |> Enum.reduce(0, fn chunk, acc ->
      {deleted, _} =
        Repo.delete_all(from(r in Row, where: r.station_id == ^station_id and r.key in ^chunk))

      acc + deleted
    end)
  end

  defp lock_active(StillfailStations.Station, station_id), do: StillfailStations.lock(station_id)

  defp lock_active(Station, station_id) do
    Repo.one(
      from(s in Station, where: s.id == ^station_id and is_nil(s.removed_at), lock: "FOR UPDATE")
    )
  end

  # ── parsing ─────────────────────────────────────────────────────────────

  defp parse_page(page) do
    rows = Map.get(page, "rows", [])

    with {:ok, epoch} <- text(page["epoch"], 64),
         true <- is_list(rows) || {:error, :invalid_page},
         :ok <- page_bounds(rows),
         {:ok, rows} <- parse_rows(rows) do
      top = rows |> Enum.map(& &1.rev) |> Enum.max(fn -> 0 end)

      {:ok,
       %{
         epoch: epoch,
         reset: page["reset"] == true,
         since: non_negative(page["since"]) || 0,
         through: max(non_negative(page["through"]) || 0, top),
         rows: rows
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_page}
    end
  end

  defp page_bounds(rows) do
    cond do
      length(rows) > @max_page_rows -> {:error, :page_too_large}
      byte_size(Jason.encode!(rows)) > @max_page_bytes -> {:error, :page_too_large}
      true -> :ok
    end
  end

  # Rows of one page are applied as one set: the latest revision of a key wins.
  defp parse_rows(rows) do
    Enum.reduce_while(rows, {:ok, %{}}, fn row, {:ok, acc} ->
      case parse_row(row) do
        {:ok, %{key: key, rev: rev} = parsed} ->
          acc =
            case acc do
              %{^key => %{rev: held}} when held >= rev -> acc
              _ -> Map.put(acc, key, parsed)
            end

          {:cont, {:ok, acc}}

        :error ->
          {:halt, {:error, :invalid_page}}
      end
    end)
    |> case do
      {:ok, by_key} -> {:ok, Map.values(by_key)}
      error -> error
    end
  end

  defp parse_row(%{"key" => key, "source" => source, "kind" => kind, "rev" => rev} = row)
       when kind in @kinds and is_integer(rev) and rev > 0 do
    with {:ok, key} <- text(JSON.strip_nul(key), 512),
         {:ok, source} <- text(JSON.strip_nul(source), 64) do
      case row do
        %{"removed" => true} ->
          {:ok, %{key: key, source: source, kind: kind, rev: rev, removed: true}}

        %{"row" => fields} when is_map(fields) ->
          fields = JSON.strip_nul(fields)

          {:ok,
           Map.merge(
             %{key: key, source: source, kind: kind, rev: rev, removed: false, row: fields},
             columns(kind, fields)
           )}

        _ ->
          :error
      end
    else
      _ -> :error
    end
  end

  defp parse_row(_row), do: :error

  # What the analysis groups and adds by, out of the row.
  defp columns("usage", f) do
    %{
      day: short(f["day"], 10),
      person: short(f["person"], 200),
      model: short(f["model"], 120),
      calls: count_of(f["calls"]),
      input: count_of(f["input"]),
      cache_read: count_of(f["cacheRead"]),
      cache_write: count_of(f["cacheWrite"]),
      output: count_of(f["output"]),
      cost: if(is_number(f["cost"]), do: f["cost"] * 1.0)
    }
  end

  defp columns("source", _f), do: columns("task", %{})

  defp columns("task", f) do
    %{
      day: nil,
      person: short(f["creator"], 200),
      model: nil,
      calls: 0,
      input: 0,
      cache_read: 0,
      cache_write: 0,
      output: 0,
      cost: nil
    }
  end

  defp short(value, max) when is_binary(value) and value != "", do: String.slice(value, 0, max)
  defp short(_value, _max), do: nil

  defp count_of(value) when is_integer(value) and value >= 0, do: value
  defp count_of(_value), do: 0

  defp text(value, max) when is_binary(value) and value != "" do
    if byte_size(value) <= max and :binary.match(value, <<0>>) == :nomatch,
      do: {:ok, value},
      else: {:error, :invalid_page}
  end

  defp text(_value, _max), do: {:error, :invalid_page}

  defp non_negative(value) when is_integer(value) and value >= 0, do: value
  defp non_negative(_value), do: nil
end
