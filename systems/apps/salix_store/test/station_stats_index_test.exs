defmodule SalixStore.StationStatsIndexTest do
  @moduledoc """
  The Stats index a station sends (`SalixStore.StationStatsIndex`) and its
  analysis (`SalixStore.StationStats`): rows of every source a station gives
  kept by revision as the Task index
  is, added up by person, source, model or day, and the chats listed; a removed
  station's rows go, and so do a removed still.fail station's.
  """
  use SystemsClock.Case, async: false

  alias SalixStore.{StationStats, StationStatsIndex, Stations, StillfailStations}

  @tenant "tnt_stats_index"
  @group "grp_stats_index"

  setup do
    SalixStore.Repo.query!("""
    DO $$
    BEGIN
      DELETE FROM salix_station_stats_index;
      DELETE FROM salix_stations;
      DELETE FROM salix_stillfail_stations;
    END $$;
    """)

    {:ok, _station, nil} = Stations.admit(@tenant, @group, id(1), %{name: "Mac"})
    {:ok, _station, nil} = Stations.admit(@tenant, @group, id(2), %{name: "Studio"})
    :ok
  end

  defp id(n), do: Base.encode16(<<n::256>>, case: :lower)

  defp usage(source, day, person, model, calls, cost, rev) do
    %{
      "key" => Enum.join([source, "usage", day, person, model], "|"),
      "source" => source,
      "kind" => "usage",
      "rev" => rev,
      "row" => %{
        "day" => day,
        "session" => "s1",
        "person" => person,
        "model" => model,
        "runtime" => "claude",
        "calls" => calls,
        "input" => calls * 100,
        "cacheRead" => calls * 10,
        "cacheWrite" => 0,
        "output" => calls * 5,
        "cost" => cost
      }
    }
  end

  defp task(source, thread, title, active, rev) do
    %{
      "key" => "#{source}|task|#{thread}",
      "source" => source,
      "kind" => "task",
      "rev" => rev,
      "row" => %{
        "thread" => thread,
        "title" => title,
        "state" => "all_done",
        "creator" => "ann@x",
        "createdAt" => 1,
        "lastActiveAt" => active
      }
    }
  end

  defp apply_page(station, rows, opts \\ []) do
    {:ok, s} = Stations.active_station(id(station))

    StationStatsIndex.apply_page(s, "dev_#{station}", %{
      "epoch" => Keyword.get(opts, :epoch, "e1"),
      "reset" => Keyword.get(opts, :reset, false),
      "since" => Keyword.get(opts, :since, 0),
      "through" => Keyword.get(opts, :through, 0),
      "rows" => rows
    })
  end

  test "every source's rows are kept by revision and added up as one" do
    assert {:ok, %{"epoch" => "e1", "through" => 3}} =
             apply_page(
               1,
               [
                 usage("self", "2026-10-28", "ann@x", "claude-opus-5-5", 2, 1.5, 1),
                 usage("stillfail", "2026-10-28", "ann@x", "claude-opus-5-5", 3, 2.0, 2),
                 task("stillfail", 7, "Fix the build", 5_000, 3)
               ],
               reset: true
             )

    assert {:ok, _} =
             apply_page(2, [usage("self", "2026-10-29", "bob@x", "gpt-6", 4, nil, 1)],
               reset: true
             )

    assert {:ok, by_person} = StationStats.usage(@group, "2026-10-28", "2026-10-29", :person)

    assert [
             %{"key" => "ann@x", "calls" => 5, "input" => 500, "cost" => 3.5},
             %{"key" => "bob@x", "calls" => 4}
           ] = by_person

    assert {:ok, by_source} = StationStats.usage(@group, "2026-10-28", "2026-10-28", :source)

    assert Enum.sort_by(by_source, & &1["key"]) |> Enum.map(&{&1["key"], &1["calls"]}) == [
             {"self", 2},
             {"stillfail", 3}
           ]

    assert [%{"source" => "stillfail", "task" => %{"title" => "Fix the build"}}] =
             StationStats.tasks(@group, 1_000)

    assert [] = StationStats.tasks(@group, 6_000)

    # a later revision replaces a row; a tombstone takes it away; a page from before what Salix holds is not applied
    assert {:ok, %{"through" => 5}} =
             apply_page(
               1,
               [
                 usage("self", "2026-10-28", "ann@x", "claude-opus-5-5", 10, 1.5, 4),
                 %{
                   "key" => "stillfail|task|7",
                   "source" => "stillfail",
                   "kind" => "task",
                   "rev" => 5,
                   "removed" => true
                 }
               ],
               since: 3,
               through: 5
             )

    assert {:ok, [%{"calls" => 13}]} =
             StationStats.usage(@group, "2026-10-28", "2026-10-28", :day)

    assert [] = StationStats.tasks(@group)

    assert {:ok, %{"epoch" => "e1", "through" => 5}} =
             apply_page(1, [usage("self", "2026-10-28", "x", "m", 1, 0.1, 9)],
               since: 7,
               through: 9
             )

    assert {:error, :invalid_span} = StationStats.usage(@group, "2026-01-01", "2027-06-01", :day)

    assert {:error, :invalid_grouping} =
             StationStats.usage(@group, "2026-10-28", "2026-10-28", :nonsense)

    assert {:error, :invalid_page} =
             apply_page(1, [
               %{"key" => "k", "source" => "self", "kind" => "other", "rev" => 1, "row" => %{}}
             ])
  end

  test "usage of one source alone" do
    status = %{
      "key" => "stillfail|source",
      "source" => "stillfail",
      "kind" => "source",
      "rev" => 3,
      "row" => %{"source" => "stillfail", "state" => "granted", "at" => 5, "scopes" => ["usage"]}
    }

    assert {:ok, _} =
             apply_page(
               1,
               [
                 usage("self", "2026-10-28", "ann@x", "m", 2, 1.0, 1),
                 usage("stillfail", "2026-10-28", "ann@x", "m", 3, 2.0, 2),
                 status
               ],
               reset: true
             )

    assert {:ok, [%{"key" => "ann@x", "calls" => 3}]} =
             StationStats.usage(@group, "2026-10-28", "2026-10-28", :person, "stillfail")
  end

  test "usage of one device alone" do
    assert {:ok, _} =
             apply_page(1, [usage("stillfail", "2026-10-28", "ann@x", "m", 2, 1.0, 1)],
               reset: true
             )

    assert {:ok, _} =
             apply_page(2, [usage("stillfail", "2026-10-28", "ann@x", "m", 5, 4.0, 1)],
               reset: true
             )

    assert {:ok, [%{"key" => "ann@x", "calls" => 7}]} =
             StationStats.usage(@group, "2026-10-28", "2026-10-28", :person, "stillfail")

    assert {:ok, [%{"key" => "ann@x", "calls" => 5}]} =
             StationStats.usage(
               @group,
               "2026-10-28",
               "2026-10-28",
               :person,
               "stillfail",
               nil,
               "dev_2"
             )

    assert {:ok, []} =
             StationStats.usage(@group, "2026-10-28", "2026-10-28", :person, nil, nil, "dev_9")
  end

  test "a removed station's rows go" do
    assert {:ok, _} =
             apply_page(1, [usage("self", "2026-10-28", "ann@x", "m", 2, 1.0, 1)], reset: true)

    assert :ok = Stations.remove(@tenant, @group, id(1))
    assert {:ok, []} = StationStats.usage(@group, "2026-10-28", "2026-10-28", :person)
  end

  test "a still.fail station's pages are held on its own record, counted with the Group's, and go with it" do
    {:ok, station} = StillfailStations.ensure(@tenant, @group, "dev_sf")

    page = fn rows, opts ->
      StationStatsIndex.apply_page(station_now("dev_sf"), "dev_sf", %{
        "epoch" => "sf1",
        "reset" => Keyword.get(opts, :reset, false),
        "since" => Keyword.get(opts, :since, 0),
        "through" => Keyword.get(opts, :through, 0),
        "rows" => rows
      })
    end

    assert station.id == "stillfail-dev_sf"

    assert {:ok, %{"epoch" => "sf1", "through" => 2}} =
             page.(
               [
                 usage("stillfail", "2026-10-28", "ann@x", "m", 3, 2.0, 1),
                 task("stillfail", 7, "Fix", 9, 2)
               ],
               reset: true
             )

    # What it held: a page that continues it applies, one that does not is not.
    assert {:ok, %{"through" => 3}} =
             page.([usage("stillfail", "2026-10-28", "bo@x", "m", 1, 0.5, 3)], since: 2)

    assert {:ok, %{"through" => 3}} =
             page.([usage("stillfail", "2026-10-28", "cy@x", "m", 1, 0.5, 9)], since: 5)

    assert {:ok, rows} =
             StationStats.usage(@group, "2026-10-28", "2026-10-28", :person, "stillfail")

    assert Enum.sort(Enum.map(rows, & &1["key"])) == ["ann@x", "bo@x"]

    assert [%{"station_id" => "stillfail-dev_sf", "source" => "stillfail"}] =
             StationStats.tasks(@group)

    # Another Group's device under the same id is not this record.
    assert {:error, :not_this_group} = StillfailStations.ensure(@tenant, "grp_other", "dev_sf")

    assert :ok = StillfailStations.remove("dev_sf")
    assert {:ok, []} = StationStats.usage(@group, "2026-10-28", "2026-10-28", :person)
    assert [] = StationStats.tasks(@group)
  end

  test "a still.fail workspace's spending added up by Task, of one person, names each Task as its Task index does" do
    {:ok, _station} = StillfailStations.ensure(@tenant, @group, "dev_sf")

    row = fn key, person, thread, station, calls, cost, rev ->
      %{
        "key" => key,
        "source" => "stillfail",
        "kind" => "usage",
        "rev" => rev,
        "row" =>
          %{
            "day" => "2026-11-02",
            "session" => key,
            "thread" => thread,
            "person" => person,
            "model" => "m",
            "runtime" => "claude",
            "calls" => calls,
            "input" => calls,
            "cacheRead" => 0,
            "cacheWrite" => 0,
            "output" => calls,
            "cost" => cost
          }
          |> then(&if(station, do: Map.put(&1, "station", station), else: &1))
      }
    end

    assert {:ok, _} =
             StationStatsIndex.apply_page(station_now("dev_sf"), "dev_sf", %{
               "epoch" => "sf1",
               "reset" => true,
               "since" => 0,
               "through" => 0,
               "rows" => [
                 row.("a", "ann@x", 7, nil, 2, 1.0, 1),
                 row.("b", "ann@x", 7, nil, 1, 0.5, 2),
                 row.("c", "ann@x", 9, "st2", 4, 2.0, 3),
                 row.("d", "bob@x", 7, nil, 8, 4.0, 4),
                 row.("e", "ann@x", nil, nil, 1, 0.25, 5)
               ]
             })

    assert {:ok, rows} =
             StationStats.usage(@group, "2026-11-01", "2026-11-03", :task, "stillfail", "ann@x")

    assert Enum.map(rows, &{&1["key"], &1["calls"], &1["cost"]}) == [
             {"station:stillfail-dev_sf:9@st2", 4, 2.0},
             {"station:stillfail-dev_sf:7", 3, 1.5},
             {nil, 1, 0.25}
           ]

    assert {:ok, [%{"key" => "station:stillfail-dev_sf:7", "calls" => 11}, _, _]} =
             StationStats.usage(@group, "2026-11-01", "2026-11-03", :task)
  end

  test "evicts excess task rows then oldest usage rows, and never source rows, on cap overflow" do
    now = SystemsClock.timestamp(:utc_datetime_usec)
    max_single = StationStatsIndex.max_rows()
    assert max_single == 100_000

    SalixStore.Repo.query!(
      """
      INSERT INTO salix_station_stats_index
        (station_id, key, tenant_id, group_id, device_id, source, kind, day, row, rev, inserted_at, updated_at)
      SELECT $1, 'stillfail|source|s' || n, $2, $3, 'dev_1', 'stillfail', 'source', NULL, '{}'::jsonb, n, $4, $4
      FROM generate_series(1, 98995::bigint) AS n
      """,
      [id(1), @tenant, @group, now]
    )

    SalixStore.Repo.query!(
      """
      INSERT INTO salix_station_stats_index
        (station_id, key, tenant_id, group_id, device_id, source, kind, day, row, rev, inserted_at, updated_at)
      SELECT $1, 'stillfail|task|t' || n, $2, $3, 'dev_1', 'stillfail', 'task', NULL, '{}'::jsonb, 98995 + n, $4, $4
      FROM generate_series(1, 1002::bigint) AS n
      """,
      [id(1), @tenant, @group, now]
    )

    SalixStore.Repo.insert_all(StationStatsIndex.Row, [
      %{
        station_id: id(1),
        key: "stillfail|usage|undated",
        tenant_id: @tenant,
        group_id: @group,
        device_id: "dev_1",
        source: "stillfail",
        kind: "usage",
        day: nil,
        row: %{},
        rev: 99_998,
        inserted_at: now,
        updated_at: now
      },
      %{
        station_id: id(1),
        key: "stillfail|usage|old_day",
        tenant_id: @tenant,
        group_id: @group,
        device_id: "dev_1",
        source: "stillfail",
        kind: "usage",
        day: "2026-01-01",
        row: %{},
        rev: 99_999,
        inserted_at: now,
        updated_at: now
      },
      %{
        station_id: id(1),
        key: "stillfail|usage|new_day",
        tenant_id: @tenant,
        group_id: @group,
        device_id: "dev_1",
        source: "stillfail",
        kind: "usage",
        day: "2026-01-02",
        row: %{},
        rev: 100_000,
        inserted_at: now,
        updated_at: now
      }
    ])

    SalixStore.Repo.update_all(
      import_query_station(id(1)),
      set: [stats_epoch: "e1", stats_through: max_single]
    )

    # First evict oldest task rows beyond the newest 1,000, keeping all usage rows.
    assert {:ok, %{"epoch" => "e1", "through" => through_1}} =
             apply_page(
               1,
               [
                 usage("stillfail", "2026-10-28", "new1@x", "m", 1, 0.1, max_single + 1),
                 usage("stillfail", "2026-10-28", "new2@x", "m", 1, 0.1, max_single + 2)
               ],
               since: max_single
             )

    assert through_1 == max_single + 2
    assert row_count(id(1)) == max_single

    refute SalixStore.Repo.get_by(StationStatsIndex.Row,
             station_id: id(1),
             key: "stillfail|task|t1"
           )

    refute SalixStore.Repo.get_by(StationStatsIndex.Row,
             station_id: id(1),
             key: "stillfail|task|t2"
           )

    assert SalixStore.Repo.get_by(StationStatsIndex.Row,
             station_id: id(1),
             key: "stillfail|task|t3"
           )

    assert SalixStore.Repo.get_by(StationStatsIndex.Row,
             station_id: id(1),
             key: "stillfail|usage|undated"
           )

    assert SalixStore.Repo.get_by(StationStatsIndex.Row,
             station_id: id(1),
             key: "stillfail|usage|old_day"
           )

    assert SalixStore.Repo.get_by(StationStatsIndex.Row,
             station_id: id(1),
             key: "stillfail|usage|new_day"
           )

    # Once only 1,000 task rows remain, evict undated usage then oldest dated usage.
    assert {:ok, %{"epoch" => "e1", "through" => through_2}} =
             apply_page(
               1,
               [
                 usage("stillfail", "2026-10-29", "new3@x", "m", 1, 0.1, max_single + 3),
                 usage("stillfail", "2026-10-29", "new4@x", "m", 1, 0.1, max_single + 4)
               ],
               since: through_1
             )

    assert through_2 == max_single + 4
    assert row_count(id(1)) == max_single

    refute SalixStore.Repo.get_by(StationStatsIndex.Row,
             station_id: id(1),
             key: "stillfail|usage|undated"
           )

    refute SalixStore.Repo.get_by(StationStatsIndex.Row,
             station_id: id(1),
             key: "stillfail|usage|old_day"
           )

    assert SalixStore.Repo.get_by(StationStatsIndex.Row,
             station_id: id(1),
             key: "stillfail|usage|new_day"
           )

    assert SalixStore.Repo.get_by(StationStatsIndex.Row,
             station_id: id(1),
             key: "stillfail|task|t3"
           )
  end

  test "evicts remaining task rows when no usage exists, rejects source-only overflow, and raises still.fail cap" do
    now = SystemsClock.timestamp(:utc_datetime_usec)
    max_single = StationStatsIndex.max_rows()
    assert max_single == 100_000
    assert StationStatsIndex.max_stillfail_rows() == 500_000

    seed_sources = fn station_id, device_id, count ->
      SalixStore.Repo.query!(
        """
        INSERT INTO salix_station_stats_index
          (station_id, key, tenant_id, group_id, device_id, source, kind, row, rev, inserted_at, updated_at)
        SELECT $1, 'stillfail|source|s' || n, $2, $3, $4, 'stillfail', 'source', '{}'::jsonb, n, $5, $5
        FROM generate_series(1, $6::bigint) AS n
        """,
        [station_id, @tenant, @group, device_id, now, count]
      )
    end

    seed_sources.(id(2), "dev_2", max_single - 1)

    SalixStore.Repo.insert_all(StationStatsIndex.Row, [
      %{
        station_id: id(2),
        key: "stillfail|task|last",
        tenant_id: @tenant,
        group_id: @group,
        device_id: "dev_2",
        source: "stillfail",
        kind: "task",
        row: %{},
        rev: max_single,
        inserted_at: now,
        updated_at: now
      }
    ])

    SalixStore.Repo.update_all(
      import_query_station(id(2)),
      set: [stats_epoch: "e2", stats_through: max_single]
    )

    new_source = %{
      "key" => "stillfail|source|new1",
      "source" => "stillfail",
      "kind" => "source",
      "rev" => max_single + 1,
      "row" => %{"source" => "stillfail", "state" => "granted", "at" => 5, "scopes" => ["usage"]}
    }

    assert {:ok, %{"epoch" => "e2", "through" => through_1}} =
             apply_page(2, [new_source], epoch: "e2", since: max_single)

    assert through_1 == max_single + 1
    assert row_count(id(2)) == max_single

    refute SalixStore.Repo.get_by(StationStatsIndex.Row,
             station_id: id(2),
             key: "stillfail|task|last"
           )

    assert SalixStore.Repo.get_by(StationStatsIndex.Row,
             station_id: id(2),
             key: "stillfail|source|new1"
           )

    # With only source rows left, exceeding the cap rolls back with :too_many_rows.
    overflow_source = %{
      "key" => "stillfail|source|new2",
      "source" => "stillfail",
      "kind" => "source",
      "rev" => max_single + 2,
      "row" => %{"source" => "stillfail", "state" => "granted", "at" => 6, "scopes" => ["usage"]}
    }

    assert {:error, :too_many_rows} =
             apply_page(2, [overflow_source], epoch: "e2", since: through_1)

    {:ok, sf} = StillfailStations.ensure(@tenant, @group, "dev_sf_stats_cap")
    on_exit(fn -> StillfailStations.remove("dev_sf_stats_cap") end)

    seed_sources.(sf.id, "dev_sf_stats_cap", max_single)

    SalixStore.Repo.update_all(
      import_query_sf(sf.id),
      set: [stats_epoch: "sf1", stats_through: max_single]
    )

    assert {:ok, %{"epoch" => "sf1", "through" => through}} =
             StationStatsIndex.apply_page(station_now("dev_sf_stats_cap"), "dev_sf_stats_cap", %{
               "epoch" => "sf1",
               "reset" => false,
               "since" => max_single,
               "through" => max_single + 1,
               "rows" => [usage("stillfail", "2026-10-28", "new@x", "m", 1, 0.1, max_single + 1)]
             })

    assert through == max_single + 1
  end

  test "strips NUL bytes from identifiers and row fields and rejects NUL bytes in epoch" do
    rows = [
      %{
        "key" => "self|usage|2026-10\0-28|ann\0@x|m\01",
        "source" => "se\0lf",
        "kind" => "usage",
        "rev" => 1,
        "row" => %{
          "day" => "2026-10\0-28",
          "person" => "ann\0@x",
          "model" => "m\01",
          "note\0key" => "a\0b",
          "calls" => 1
        }
      },
      %{
        "key" => "self|task|t1",
        "source" => "self",
        "kind" => "task",
        "rev" => 2,
        "row" => %{
          "thread" => "t1",
          "title" => "hello\0world",
          "creator" => "\0",
          "state" => "all_done",
          "createdAt" => 1,
          "lastActiveAt" => 2
        }
      }
    ]

    assert {:ok, %{"epoch" => "e1", "through" => 2}} = apply_page(1, rows, reset: true)

    saved =
      SalixStore.Repo.get_by!(StationStatsIndex.Row,
        station_id: id(1),
        key: "self|usage|2026-10-28|ann@x|m1"
      )

    assert saved.source == "self"
    assert saved.day == "2026-10-28"
    assert saved.person == "ann@x"
    assert saved.model == "m1"
    assert saved.row["notekey"] == "ab"

    saved_task =
      SalixStore.Repo.get_by!(StationStatsIndex.Row,
        station_id: id(1),
        key: "self|task|t1"
      )

    assert saved_task.person == nil
    assert saved_task.row["title"] == "helloworld"

    tombstone = %{
      "key" => "self|usage|2026-10\0-28|ann\0@x|m\01",
      "source" => "se\0lf",
      "kind" => "usage",
      "rev" => 3,
      "removed" => true
    }

    assert {:ok, %{"epoch" => "e1", "through" => 3}} =
             apply_page(1, [tombstone], epoch: "e1", since: 2)

    refute SalixStore.Repo.get_by(StationStatsIndex.Row,
             station_id: id(1),
             key: "self|usage|2026-10-28|ann@x|m1"
           )

    assert {:error, :invalid_page} =
             apply_page(1, [usage("self", "2026-10-28", "ann@x", "m1", 1, 0.1, 4)],
               epoch: "e\01",
               since: 3
             )
  end

  test "maintains stats_row_count without count(*) on reset, pure updates, incremental inserts, and tombstones" do
    {:ok, _sf} = StillfailStations.ensure(@tenant, @group, "dev_sf_count")
    on_exit(fn -> StillfailStations.remove("dev_sf_count") end)

    {res, reset_queries} =
      capture_sql(fn ->
        apply_page(
          1,
          [
            usage("self", "2026-10-28", "ann@x", "m1", 2, 1.0, 1),
            usage("self", "2026-10-29", "bob@x", "m1", 3, 2.0, 2),
            task("self", 1, "Initial", 10, 3)
          ],
          reset: true
        )
      end)

    assert {:ok, %{"epoch" => "e1", "through" => 3}} = res
    refute any_full_count_query?(reset_queries)
    assert station_record(id(1)).stats_row_count == 3

    # Pure DO UPDATE backfill page (no net new rows): skips count(*), keeps stats_row_count at 3.
    {res, update_queries} =
      capture_sql(fn ->
        apply_page(
          1,
          [
            usage("self", "2026-10-28", "ann@x", "m1", 20, 5.0, 4),
            task("self", 1, "Updated", 20, 5)
          ],
          since: 3,
          through: 5
        )
      end)

    assert {:ok, %{"through" => 5}} = res
    refute any_full_count_query?(update_queries)
    assert station_record(id(1)).stats_row_count == 3

    # Incremental insert page well below cap: skips count(*), increments stats_row_count to 5.
    {res, insert_queries} =
      capture_sql(fn ->
        apply_page(
          1,
          [
            usage("self", "2026-10-30", "cy@x", "m1", 1, 0.5, 6),
            task("self", 2, "Second", 30, 7)
          ],
          since: 5,
          through: 7
        )
      end)

    assert {:ok, %{"through" => 7}} = res
    refute any_full_count_query?(insert_queries)
    assert station_record(id(1)).stats_row_count == 5

    # Batched tombstones (1 valid, 1 missing key): skips count(*), decrements only by actual deletions.
    {res, tombstone_queries} =
      capture_sql(fn ->
        apply_page(
          1,
          [
            %{
              "key" => "self|task|1",
              "source" => "self",
              "kind" => "task",
              "rev" => 8,
              "removed" => true
            },
            %{
              "key" => "self|task|nonexistent",
              "source" => "self",
              "kind" => "task",
              "rev" => 9,
              "removed" => true
            }
          ],
          since: 7,
          through: 9
        )
      end)

    assert {:ok, %{"through" => 9}} = res
    refute any_full_count_query?(tombstone_queries)
    assert station_record(id(1)).stats_row_count == 4
    assert row_count(id(1)) == 4

    # Simulated pre-migration station with stats_row_count = nil calibrates on next net insert.
    SalixStore.Repo.update_all(import_query_station(id(1)), set: [stats_row_count: nil])

    {res, calibrate_queries} =
      capture_sql(fn ->
        apply_page(1, [task("self", 3, "Third", 40, 10)], since: 9, through: 10)
      end)

    assert {:ok, %{"through" => 10}} = res
    assert any_full_count_query?(calibrate_queries)
    assert station_record(id(1)).stats_row_count == 5

    # StillfailStations.Station tracks stats_row_count identically without count(*).
    {res, sf_queries} =
      capture_sql(fn ->
        StationStatsIndex.apply_page(station_now("dev_sf_count"), "dev_sf_count", %{
          "epoch" => "sf1",
          "reset" => true,
          "since" => 0,
          "through" => 2,
          "rows" => [
            usage("stillfail", "2026-10-28", "ann@x", "m1", 2, 1.0, 1),
            task("stillfail", 1, "SF task", 10, 2)
          ]
        })
      end)

    assert {:ok, %{"epoch" => "sf1", "through" => 2}} = res
    refute any_full_count_query?(sf_queries)
    assert station_now("dev_sf_count").stats_row_count == 2

    # delete_station clears stats_row_count alongside stats_epoch/stats_through.
    assert :ok = StationStatsIndex.delete_station(id(1))
    assert station_record(id(1)).stats_row_count == nil
  end

  defp capture_sql(fun) do
    owner = self()
    handler = {__MODULE__, :sql_capture, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:salix_store, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if self() == owner and is_binary(query) do
            send(owner, {:captured_sql, query})
          end
        end,
        nil
      )

    try do
      result = fun.()
      {result, drain_captured_sql()}
    after
      :telemetry.detach(handler)
    end
  end

  defp drain_captured_sql(acc \\ []) do
    receive do
      {:captured_sql, query} -> drain_captured_sql([query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp any_full_count_query?(queries) do
    Enum.any?(queries, fn q ->
      q =~ ~r/SELECT\s+count\(\*\)\s+FROM\s+"salix_station_stats_index"/i
    end)
  end

  defp station_record(station_id),
    do: SalixStore.Repo.get!(SalixStore.Stations.Station, station_id)

  defp row_count(station_id) do
    import Ecto.Query

    SalixStore.Repo.aggregate(
      from(r in StationStatsIndex.Row, where: r.station_id == ^station_id),
      :count
    )
  end

  defp import_query_station(station_id) do
    import Ecto.Query
    from(s in SalixStore.Stations.Station, where: s.id == ^station_id)
  end

  defp import_query_sf(station_id) do
    import Ecto.Query
    from(s in StillfailStations.Station, where: s.id == ^station_id)
  end

  defp station_now(device),
    do: SalixStore.Repo.get(StillfailStations.Station, StillfailStations.id(device))
end
