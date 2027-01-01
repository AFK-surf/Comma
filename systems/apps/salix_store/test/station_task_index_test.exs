defmodule SalixStore.StationTaskIndexTest do
  @moduledoc """
  The Task index a station sends (`SalixStore.StationTaskIndex`): a reset
  replaces the station's rows, later pages of the same epoch add to them and
  tombstones delete; a page Salix cannot continue from is not applied and
  Salix answers what it holds. Removing or moving the station deletes its
  rows.
  """
  use SystemsClock.Case, async: false

  import Ecto.Query

  alias SalixStore.{Repo, StationTaskIndex, Stations}
  alias SalixStore.StationTaskIndex.Row

  @tenant "tnt_task_index"
  @group "grp_task_index_a"
  @other_group "grp_task_index_b"

  setup do
    Repo.query!("WITH _a AS (DELETE FROM salix_station_task_index) DELETE FROM salix_stations")
    {:ok, station, nil} = Stations.admit(@tenant, @group, id(1), %{name: "Mac"})
    {:ok, station: station}
  end

  defp id(n), do: Base.encode16(<<n::256>>, case: :lower)

  defp row(thread, rev, fields \\ %{}) do
    Map.merge(
      %{
        "thread" => thread,
        "rev" => rev,
        "title" => "Task #{thread}",
        "status" => "in_progress",
        "created_by" => "usr_1",
        "created_at" => 1_000,
        "last_activity_at" => 2_000,
        "runtime" => "codex",
        "model" => "gpt-5.5"
      },
      fields
    )
  end

  defp page(epoch, rows, opts \\ []) do
    %{
      "epoch" => epoch,
      "reset" => Keyword.get(opts, :reset, false),
      "since" => Keyword.get(opts, :since, 0),
      "through" => Keyword.get(opts, :through, 0),
      "rows" => rows
    }
  end

  defp apply_page(page, device \\ "dev_1") do
    {:ok, station} = Stations.active_station(id(1))
    StationTaskIndex.apply_page(station, device, page)
  end

  defp rows(station_id \\ id(1)) do
    Repo.all(from(r in Row, where: r.station_id == ^station_id, order_by: r.thread))
    |> Map.new(&{&1.thread, &1})
  end

  test "a reset replaces the rows; later pages add, update and delete by revision" do
    assert {:ok, %{"epoch" => nil, "through" => 0}} = apply_page(page("e1", []))
    assert rows() == %{}

    assert {:ok, %{"epoch" => "e1", "through" => 2}} =
             apply_page(page("e1", [row("EMBER/1", 1), row("EMBER/2", 2)], reset: true))

    assert %{"EMBER/1" => first, "EMBER/2" => _} = rows()
    assert {first.group_id, first.device_id, first.status} == {@group, "dev_1", "in_progress"}

    # A station from before labels sends none: the Task has none.
    assert first.labels == []

    # A later page of the same epoch: a status change with labels, a new Task, a tombstone.
    later = [
      row("EMBER/1", 3, %{"status" => "needs_review", "labels" => ["lbl_b", "lbl_a", "lbl_b"]}),
      row("EMBER/3", 4),
      %{"thread" => "EMBER/2", "rev" => 5, "removed" => true}
    ]

    assert {:ok, %{"epoch" => "e1", "through" => 5}} =
             apply_page(page("e1", later, since: 2, through: 5), "dev_2")

    held = rows()
    assert Map.keys(held) == ["EMBER/1", "EMBER/3"]
    assert {held["EMBER/1"].status, held["EMBER/1"].rev} == {"needs_review", 3}
    assert held["EMBER/1"].labels == ["lbl_a", "lbl_b"]
    # Salix stamps the Device of the run each page came on.
    assert held["EMBER/3"].device_id == "dev_2"

    # A page sent again after Salix held it changes nothing: the removed
    # Task does not come back.
    assert {:ok, %{"through" => 5}} =
             apply_page(page("e1", [row("EMBER/2", 2), row("EMBER/1", 1)], through: 2))

    assert Map.keys(rows()) == ["EMBER/1", "EMBER/3"]
    assert rows()["EMBER/1"].status == "needs_review"

    # A reset with a new epoch replaces every row.
    assert {:ok, %{"epoch" => "e2", "through" => 1}} =
             apply_page(page("e2", [row("EMBER/9", 1)], reset: true))

    assert Map.keys(rows()) == ["EMBER/9"]
  end

  test "a page Salix cannot continue from is not applied, and Salix says what it holds" do
    {:ok, _} = apply_page(page("e1", [row("EMBER/1", 1)], reset: true))

    # Another epoch without a reset: the station must send all of it again.
    assert {:ok, %{"epoch" => "e1", "through" => 1}} =
             apply_page(page("e2", [row("EMBER/2", 2)], since: 1))

    # A gap: it starts after what Salix holds.
    assert {:ok, %{"epoch" => "e1", "through" => 1}} =
             apply_page(page("e1", [row("EMBER/3", 5)], since: 4))

    assert Map.keys(rows()) == ["EMBER/1"]
  end

  test "pages are bounded and carry no participant threads" do
    many = for n <- 1..(StationTaskIndex.max_page_rows() + 1), do: row("EMBER/#{n}", n)
    assert {:error, :page_too_large} = apply_page(page("e1", many, reset: true))

    long = String.duplicate("x", 400)
    big = for n <- 1..180, do: row("EMBER/#{n}", n, %{"title" => long})
    assert {:error, :page_too_large} = apply_page(page("e1", big, reset: true))

    # Another station's Task this station only takes part in.
    assert {:error, :invalid_page} = apply_page(page("e1", [row("TASK/1", 1)], reset: true))

    too_many_labels = for n <- 1..21, do: "lbl_#{n}"

    assert {:error, :invalid_page} =
             apply_page(
               page("e1", [row("EMBER/1", 1, %{"labels" => too_many_labels})], reset: true)
             )

    assert {:error, :invalid_page} =
             apply_page(page("e1", [row("EMBER/1", 1, %{"status" => "x"})]))

    assert {:error, :invalid_page} = apply_page(%{"rows" => []})

    # A title is cut to 120 characters.
    {:ok, _} = apply_page(page("e1", [row("EMBER/1", 1, %{"title" => long})], reset: true))
    assert String.length(rows()["EMBER/1"].title) == 120
  end

  test "a row says what its chat asks of whom, within bounds; a station from before says nothing" do
    asks = %{
      "attention" => "need",
      "waits_for" => ["Ann@X", "bob@x", "ann@x"],
      "note" => "  " <> String.duplicate("n", 310),
      "url" => "https://still.fail/c/1"
    }

    {:ok, _} =
      apply_page(page("e1", [row("EMBER/1", 1, asks), row("EMBER/2", 2)], reset: true))

    held = rows()

    assert {held["EMBER/1"].attention, held["EMBER/1"].waits_for, held["EMBER/1"].url} ==
             {"need", ["ann@x", "bob@x"], "https://still.fail/c/1"}

    # A note is cut to 300 characters, as a title is cut.
    assert held["EMBER/1"].note == String.duplicate("n", 300)

    assert {held["EMBER/2"].attention, held["EMBER/2"].waits_for, held["EMBER/2"].note,
            held["EMBER/2"].url} == {nil, [], nil, nil}

    # A later revision that asks nothing any more clears what the row said.
    {:ok, _} = apply_page(page("e1", [row("EMBER/1", 3)], since: 2))
    assert {rows()["EMBER/1"].attention, rows()["EMBER/1"].waits_for} == {nil, []}

    nine = for n <- 1..9, do: "p#{n}@x"

    for bad <- [
          %{"attention" => "waiting"},
          %{"waits_for" => nine},
          %{"waits_for" => [String.duplicate("a", 199) <> "@x"]},
          %{"waits_for" => "ann@x"},
          %{"note" => 7},
          %{"url" => "http://still.fail/c/1"},
          %{"url" => "https://" <> String.duplicate("u", 493)}
        ] do
      assert {:error, :invalid_page} =
               apply_page(page("e1", [row("EMBER/1", 1, bad)], reset: true)),
             inspect(bad)
    end
  end

  test "a station holds at most max_rows Tasks" do
    now = SystemsClock.timestamp(:utc_datetime_usec)

    1..StationTaskIndex.max_rows()
    |> Enum.chunk_every(2_000)
    |> Enum.each(fn chunk ->
      Repo.insert_all(
        Row,
        for n <- chunk do
          %{
            station_id: id(1),
            thread: "EMBER/#{n}",
            tenant_id: @tenant,
            group_id: @group,
            task: "EMBER/#{n}",
            title: "t",
            status: "in_progress",
            created_at: 0,
            last_activity_at: 0,
            rev: n,
            inserted_at: now,
            updated_at: now
          }
        end
      )
    end)

    Repo.update_all(from(s in Stations.Station, where: s.id == ^id(1)),
      set: [index_epoch: "e1", index_through: StationTaskIndex.max_rows()]
    )

    since = StationTaskIndex.max_rows()

    assert {:error, :too_many_tasks} =
             apply_page(page("e1", [row("EMBER/new", since + 1)], since: since))

    # An update of a held Task still applies.
    assert {:ok, _} =
             apply_page(page("e1", [row("EMBER/1", since + 1)], since: since))
  end

  test "evicts oldest archived, then cancelled, then done rows when a page exceeds the cap" do
    now = SystemsClock.timestamp(:utc_datetime_usec)
    max = StationTaskIndex.max_rows()

    1..max
    |> Enum.chunk_every(2_000)
    |> Enum.each(fn chunk ->
      Repo.insert_all(
        Row,
        for n <- chunk do
          {status, active_at} =
            case n do
              1 -> {"done", 1}
              2 -> {"cancelled", 10}
              3 -> {"archived", 50}
              _ -> {"in_progress", 100 + n}
            end

          %{
            station_id: id(1),
            thread: "EMBER/#{n}",
            tenant_id: @tenant,
            group_id: @group,
            task: "EMBER/#{n}",
            title: "t",
            status: status,
            created_at: 0,
            last_activity_at: active_at,
            rev: n,
            inserted_at: now,
            updated_at: now
          }
        end
      )
    end)

    Repo.update_all(from(s in Stations.Station, where: s.id == ^id(1)),
      set: [index_epoch: "e1", index_through: max]
    )

    # Strict status order: archived (even newer than cancelled/done) is evicted first.
    assert {:ok, %{"epoch" => "e1", "through" => through_1}} =
             apply_page(page("e1", [row("EMBER/new1", max + 1)], since: max))

    assert through_1 == max + 1
    assert Repo.aggregate(from(r in Row, where: r.station_id == ^id(1)), :count) == max
    refute Repo.get_by(Row, station_id: id(1), thread: "EMBER/3")
    assert Repo.get_by(Row, station_id: id(1), thread: "EMBER/2")
    assert Repo.get_by(Row, station_id: id(1), thread: "EMBER/1")
    assert Repo.get_by(Row, station_id: id(1), thread: "EMBER/new1")

    # Next, cancelled is evicted while done remains.
    assert {:ok, %{"epoch" => "e1", "through" => through_2}} =
             apply_page(page("e1", [row("EMBER/new2", max + 2)], since: through_1))

    assert through_2 == max + 2
    assert Repo.aggregate(from(r in Row, where: r.station_id == ^id(1)), :count) == max
    refute Repo.get_by(Row, station_id: id(1), thread: "EMBER/2")
    assert Repo.get_by(Row, station_id: id(1), thread: "EMBER/1")
    assert Repo.get_by(Row, station_id: id(1), thread: "EMBER/new2")

    # Once archived and cancelled are exhausted, evict oldest done row instead of deadlocking.
    assert {:ok, %{"epoch" => "e1", "through" => through_3}} =
             apply_page(page("e1", [row("EMBER/new3", max + 3)], since: through_2))

    assert through_3 == max + 3
    assert Repo.aggregate(from(r in Row, where: r.station_id == ^id(1)), :count) == max
    refute Repo.get_by(Row, station_id: id(1), thread: "EMBER/1")
    assert Repo.get_by(Row, station_id: id(1), thread: "EMBER/new3")

    # With only non-terminal rows left, exceeding the cap still rolls back with :too_many_tasks.
    assert {:error, :too_many_tasks} =
             apply_page(page("e1", [row("EMBER/new4", max + 4)], since: through_3))

    # A previously evicted thread re-inserts cleanly at a newer revision once room exists.
    assert {:ok, %{"epoch" => "e1", "through" => through_4}} =
             apply_page(
               page(
                 "e1",
                 [
                   %{"thread" => "EMBER/new3", "rev" => max + 4, "removed" => true},
                   row("EMBER/3", max + 5, %{"status" => "in_progress"})
                 ],
                 since: through_3
               )
             )

    assert through_4 == max + 5
    assert %{status: "in_progress"} = Repo.get_by(Row, station_id: id(1), thread: "EMBER/3")
    refute Repo.get_by(Row, station_id: id(1), thread: "EMBER/new3")
  end

  test "a still.fail station uses max_stillfail_rows and evicts oldest archived rows past the cap" do
    now = SystemsClock.timestamp(:utc_datetime_usec)
    max_single = StationTaskIndex.max_rows()
    max_sf = StationTaskIndex.max_stillfail_rows()
    assert max_sf == 50_000

    {:ok, sf} = SalixStore.StillfailStations.ensure(@tenant, @group, "dev_sf_cap")
    on_exit(fn -> SalixStore.StillfailStations.remove("dev_sf_cap") end)

    1..(max_single + 1)
    |> Enum.chunk_every(5_000)
    |> Enum.each(fn chunk ->
      Repo.insert_all(
        Row,
        for n <- chunk do
          %{
            station_id: sf.id,
            thread: "SF/#{n}",
            tenant_id: @tenant,
            group_id: @group,
            device_id: "dev_sf_cap",
            task: "SF/#{n}",
            title: "t",
            status: "in_progress",
            created_at: 0,
            last_activity_at: 1_000 + n,
            rev: n,
            inserted_at: now,
            updated_at: now
          }
        end
      )
    end)

    Repo.update_all(
      from(s in SalixStore.StillfailStations.Station, where: s.id == ^sf.id),
      set: [index_epoch: "sf1", index_through: max_single + 1]
    )

    sf_now = Repo.get!(SalixStore.StillfailStations.Station, sf.id)

    assert {:ok, %{"epoch" => "sf1", "through" => through_1}} =
             StationTaskIndex.apply_page(
               sf_now,
               "dev_sf_cap",
               page("sf1", [row("SF/over_single", max_single + 2)], since: max_single + 1)
             )

    assert through_1 == max_single + 2

    (max_single + 3)..max_sf
    |> Enum.chunk_every(5_000)
    |> Enum.each(fn chunk ->
      Repo.insert_all(
        Row,
        for n <- chunk do
          %{
            station_id: sf.id,
            thread: "SF/#{n}",
            tenant_id: @tenant,
            group_id: @group,
            device_id: "dev_sf_cap",
            task: "SF/#{n}",
            title: "t",
            status: "in_progress",
            created_at: 0,
            last_activity_at: 1_000 + n,
            rev: n,
            inserted_at: now,
            updated_at: now
          }
        end
      )
    end)

    # Mark two rows as archived; SF/1 is older and must be evicted first.
    Repo.update_all(
      from(r in Row, where: r.station_id == ^sf.id and r.thread in ["SF/1", "SF/2"]),
      set: [status: "archived", last_activity_at: 1]
    )

    Repo.update_all(
      from(r in Row, where: r.station_id == ^sf.id and r.thread == "SF/2"),
      set: [last_activity_at: 2]
    )

    Repo.update_all(
      from(s in SalixStore.StillfailStations.Station, where: s.id == ^sf.id),
      set: [index_through: max_sf]
    )

    sf_full = Repo.get!(SalixStore.StillfailStations.Station, sf.id)

    assert {:ok, %{"epoch" => "sf1", "through" => through_2}} =
             StationTaskIndex.apply_page(
               sf_full,
               "dev_sf_cap",
               page("sf1", [row("SF/over_cap", max_sf + 1)], since: max_sf)
             )

    assert through_2 == max_sf + 1
    assert Repo.aggregate(from(r in Row, where: r.station_id == ^sf.id), :count) == max_sf
    refute Repo.get_by(Row, station_id: sf.id, thread: "SF/1")
    assert Repo.get_by(Row, station_id: sf.id, thread: "SF/2")
    assert Repo.get_by(Row, station_id: sf.id, thread: "SF/over_cap")
  end

  test "apply_device_page eviction stays scoped to the page's group_id" do
    now = SystemsClock.timestamp(:utc_datetime_usec)
    max = StationTaskIndex.max_rows()
    station_id = "desktop-shared-cap"

    1..max
    |> Enum.chunk_every(2_000)
    |> Enum.each(fn chunk ->
      Repo.insert_all(
        Row,
        for n <- chunk do
          {group_id, status} =
            if n == 1 do
              {@other_group, "archived"}
            else
              {@group, "in_progress"}
            end

          %{
            station_id: station_id,
            thread: "DEV/#{n}",
            tenant_id: @tenant,
            group_id: group_id,
            device_id: "dev_shared",
            task: "DEV/#{n}",
            title: "t",
            status: status,
            created_at: 0,
            last_activity_at: n,
            rev: n,
            inserted_at: now,
            updated_at: now
          }
        end
      )
    end)

    scope = %{
      station_id: station_id,
      tenant_id: @tenant,
      group_id: @group,
      device_id: "dev_shared"
    }

    cursor = %{"epoch" => "d1", "through" => max}

    # Must not evict @other_group's archived row to make room for @group.
    assert {:error, :too_many_tasks} =
             StationTaskIndex.apply_device_page(
               scope,
               cursor,
               page("d1", [row("DEV/new1", max + 1)], since: max)
             )

    assert Repo.get_by(Row, station_id: station_id, thread: "DEV/1")

    # Once @group itself has an archived row, that row is evicted and @other_group stays untouched.
    Repo.update_all(
      from(r in Row, where: r.station_id == ^station_id and r.thread == "DEV/2"),
      set: [status: "archived"]
    )

    assert {:ok, %{"epoch" => "d1", "through" => through}} =
             StationTaskIndex.apply_device_page(
               scope,
               cursor,
               page("d1", [row("DEV/new1", max + 1)], since: max)
             )

    assert through == max + 1
    assert Repo.get_by(Row, station_id: station_id, thread: "DEV/1")
    refute Repo.get_by(Row, station_id: station_id, thread: "DEV/2")
    assert Repo.get_by(Row, station_id: station_id, thread: "DEV/new1")
  end

  test "a Group lists its stations' Tasks, the latest activity first" do
    {:ok, _} =
      apply_page(
        page(
          "e1",
          [
            row("EMBER/1", 1, %{"last_activity_at" => 3_000}),
            row("EMBER/2", 2, %{"last_activity_at" => 5_000, "status" => "needs_review"})
          ],
          reset: true
        )
      )

    {:ok, _other, nil} = Stations.admit(@tenant, @other_group, id(2))
    {:ok, other} = Stations.active_station(id(2))

    {:ok, _} =
      StationTaskIndex.apply_page(other, "dev_2", page("e1", [row("EMBER/9", 1)], reset: true))

    assert [
             %{
               thread: "EMBER/2",
               status: "needs_review",
               device_id: "dev_1",
               last_activity_at: 5_000
             },
             %{thread: "EMBER/1", station_id: station_id, last_activity_at: 3_000}
           ] = StationTaskIndex.list_group(@group)

    assert station_id == id(1)
    assert [%{thread: "EMBER/2"}] = StationTaskIndex.list_group(@group, 1)
  end

  test "a Group's Tasks a page at a time, by creator, status, attention, time and source, each page after the last" do
    Repo.query!("DELETE FROM salix_stillfail_stations")

    {:ok, _} =
      apply_page(
        page(
          "e1",
          [
            row("EMBER/1", 1, %{"last_activity_at" => 3_000, "created_by" => "ann@x"}),
            row("EMBER/2", 2, %{
              "last_activity_at" => 5_000,
              "created_by" => "bob@x",
              "attention" => "done",
              "waits_for" => ["Ann@X"]
            }),
            row("EMBER/3", 3, %{
              "last_activity_at" => 5_000,
              "created_by" => "ann@x",
              "status" => "done"
            })
          ],
          reset: true
        )
      )

    {:ok, sf} = SalixStore.StillfailStations.ensure(@tenant, @group, "dev_sf")

    {:ok, _} =
      StationTaskIndex.apply_page(
        sf,
        "dev_sf",
        page(
          "s1",
          [
            row("7", 1, %{
              "last_activity_at" => 4_000,
              "title" => "社区 APP 的 MVP",
              "note" => "Waiting for the 100% design review"
            })
          ],
          reset: true
        )
      )

    page_of = fn opts ->
      {rows, more?} = StationTaskIndex.page_group(@group, opts)
      {Enum.map(rows, & &1.thread), more?}
    end

    assert page_of.(limit: 2) == {["EMBER/2", "EMBER/3"], true}
    {[_, last], true} = StationTaskIndex.page_group(@group, limit: 2)

    assert page_of.(limit: 2, after: {last.last_activity_at, last.station_id, last.thread}) ==
             {["7", "EMBER/1"], false}

    assert page_of.(created_by: "ann@x") == {["EMBER/3", "EMBER/1"], false}
    assert page_of.(status: "done") == {["EMBER/3"], false}
    # Who a chat waits for is not who made it.
    assert page_of.(waits_for: "ANN@x") == {["EMBER/2"], false}
    assert page_of.(attention: "done") == {["EMBER/2"], false}
    assert page_of.(attention: "need") == {[], false}
    assert page_of.(since: 4_500) == {["EMBER/2", "EMBER/3"], false}
    assert page_of.(source: "stillfail") == {["7"], false}
    # One still.fail workspace's chats, by its device.
    assert page_of.(device_id: "dev_sf") == {["7"], false}
    assert page_of.(device_id: "dev_other") == {[], false}
    # Words of a title or a note, any case; LIKE's wildcards are only words.
    assert page_of.(query: "app 的 mvp") == {["7"], false}
    assert page_of.(query: "100% DESIGN") == {["7"], false}
    assert page_of.(query: "Task EMBER/") == {["EMBER/2", "EMBER/3", "EMBER/1"], false}
    assert page_of.(query: "%") == {["7"], false}
    assert page_of.(query: "_") == {[], false}
  end

  test "query matches Monoid (still.fail) chat links across origins, path forms, and session keys" do
    Repo.query!("DELETE FROM salix_stillfail_stations")
    {:ok, sf} = SalixStore.StillfailStations.ensure(@tenant, @group, "dev_sf")

    ws = "01M3KMWTQNRGFX3QYM1SQ4FD8E"
    st = "ac491e50f53506ca5e367ef01f6fd6db81e0b844172550d38249e84e18cd12f0"

    {:ok, _} =
      StationTaskIndex.apply_page(
        sf,
        "dev_sf",
        page(
          "s1",
          [
            row("10", 1, %{
              "last_activity_at" => 4_000,
              "title" => "First chat",
              "url" => "https://app.still.fail/o/#{ws}/#{st}/chat%3Ac-a9be46"
            }),
            row("11", 2, %{
              "last_activity_at" => 5_000,
              "title" => "Prefix sibling",
              "url" => "https://app.still.fail/o/#{ws}/#{st}/chat%3Ac-a9be46999"
            }),
            row("12", 3, %{
              "last_activity_at" => 6_000,
              "title" => "Legacy link",
              "url" => "https://app.monoid.zone/chats/c-legacy"
            })
          ],
          reset: true
        )
      )

    page_of = fn query ->
      {rows, more?} = StationTaskIndex.page_group(@group, source: "stillfail", query: query)
      {Enum.map(rows, & &1.thread), more?}
    end

    # Cross-origin /o/ link (youdid.wtf vs still.fail) matches exact chat, not prefix sibling.
    assert page_of.("https://app.youdid.wtf/o/#{ws}/#{st}/chat%3Ac-a9be46") == {["10"], false}
    # Unencoded colon, query params, and fragment on another Monoid host still match.
    assert page_of.("https://app.monoid.build/o/#{ws}/#{st}/chat:c-a9be46?entry=5#top") ==
             {["10"], false}

    # /w/<ws>/s/<station>/chats/<key> matches stored /o/ link.
    assert page_of.("https://app.youdid.wtf/w/#{ws}/s/#{st}/chats/chat%3Ac-a9be46") ==
             {["10"], false}

    # Raw session key with colon matches percent-encoded stored URL.
    assert page_of.("chat:c-a9be46999") == {["11"], false}
    # Single-station /chats/<key> URL matches across hosts.
    assert page_of.("https://app.youdid.wtf/chats/c-legacy") == {["12"], false}
  end

  test "members list every Comma station's Task and exclude still.fail chats" do
    Repo.query!("DELETE FROM salix_stillfail_stations")

    {:ok, _} =
      apply_page(
        page(
          "e1",
          [
            row("EMBER/1", 1, %{"last_activity_at" => 1_000}),
            # A Comma station's row keeps no link: only still.fail's open in still.fail.
            row("EMBER/2", 2, %{"last_activity_at" => 2_000, "url" => "https://x.test/2"})
          ],
          reset: true
        )
      )

    {:ok, sf} = SalixStore.StillfailStations.ensure(@tenant, @group, "dev_sf")

    # More unlisted chats than a list holds (500), all newer than the listed ones: they must not push them out.
    unlisted =
      for n <- 1..520,
          do:
            row("#{n}", n, %{
              "last_activity_at" => 10_000 + n,
              "url" => "https://still.fail/c/#{n}"
            })

    listed = [
      row("900", 900, %{
        "last_activity_at" => 3_000,
        "router" => true,
        "url" => "https://still.fail/c/900"
      }),
      # Another station of the workspace's chat.
      row("12@st_b", 901, %{
        "last_activity_at" => 4_000,
        "router" => true,
        "url" => "https://still.fail/c/12"
      }),
      # Not `true`: not the Router's.
      row("902", 902, %{
        "last_activity_at" => 5_000,
        "router" => "yes",
        "url" => "https://still.fail/c/902"
      }),
      # The Router's, with no page to open it on.
      row("903", 903, %{"last_activity_at" => 6_000, "router" => true})
    ]

    [first | later] = Enum.chunk_every(unlisted ++ listed, StationTaskIndex.max_page_rows())
    {:ok, held} = StationTaskIndex.apply_page(sf, "dev_sf", page("s1", first, reset: true))

    for rows <- later, reduce: held do
      %{"through" => through} ->
        {:ok, held} =
          StationTaskIndex.apply_page(sf, "dev_sf", page("s1", rows, since: through))

        held
    end

    # The Router's list keeps every row, the latest 500, and says which ones it wrote in.
    all = StationTaskIndex.list_group(@group)
    assert length(all) == 500
    assert [%{thread: "520", router: false, url: "https://still.fail/c/520"} | _] = all
    assert StationTaskIndex.get(@group, sf.id, "903").router

    # Personal Comma member list returns only Comma stations, never still.fail rows.
    assert [
             %{thread: "EMBER/2", url: nil},
             %{thread: "EMBER/1", url: nil}
           ] = StationTaskIndex.list_for_members(@group)
  end

  test "participants normalization is preserved in list_group while list_for_members/1 excludes still.fail rows" do
    {:ok, sf_a} = SalixStore.StillfailStations.ensure(@tenant, @group, "dev_sf_a")
    {:ok, sf_b} = SalixStore.StillfailStations.ensure(@tenant, @group, "dev_sf_b")

    # Invalid participant email is rejected.
    assert {:error, :invalid_page} =
             StationTaskIndex.apply_page(
               sf_a,
               "dev_sf_a",
               page("p_bad", [row("bad", 1, %{"participants" => ["not-an-email"]})], reset: true)
             )

    rows_a = [
      row("r-router", 1, %{
        "last_activity_at" => 10_000,
        "router" => true,
        "created_by" => "teammate@co.test",
        "url" => "https://app.monoid.zone/chats/r-router"
      }),
      row("r-created", 2, %{
        "last_activity_at" => 9_000,
        "created_by" => "  Owner@Comma.Test ",
        "url" => "https://app.monoid.zone/chats/r-created"
      }),
      row("r-waits", 3, %{
        "last_activity_at" => 8_000,
        "created_by" => "teammate@co.test",
        "waits_for" => ["  Owner-Alt@Monoid.Test "],
        "url" => "https://app.monoid.zone/chats/r-waits"
      }),
      row("r-participant", 4, %{
        "last_activity_at" => 7_000,
        "created_by" => "teammate@co.test",
        "participants" => ["  Owner@Comma.Test ", "owner@comma.test", "peer@co.test"],
        "url" => "https://app.monoid.zone/chats/r-participant"
      }),
      row("r-third-party", 5, %{
        "last_activity_at" => 6_000,
        "created_by" => "teammate@co.test",
        "participants" => ["peer@co.test"],
        "url" => "https://app.monoid.zone/chats/r-third-party"
      })
    ]

    # Station B has a chat referencing owner-alt@monoid.test, which is ONLY bound to dev_sf_a.
    rows_b = [
      row("b-other-device-email", 1, %{
        "last_activity_at" => 11_000,
        "created_by" => "owner-alt@monoid.test",
        "url" => "https://app.monoid.zone/chats/b-other"
      })
    ]

    assert {:ok, _} =
             StationTaskIndex.apply_page(sf_a, "dev_sf_a", page("p1", rows_a, reset: true))

    assert {:ok, _} =
             StationTaskIndex.apply_page(sf_b, "dev_sf_b", page("p1", rows_b, reset: true))

    # Participants are stored lowercased, trimmed, and deduplicated, and stay queryable via get/list_group for CFT & Router.
    assert StationTaskIndex.get(@group, sf_a.id, "r-participant").participants == [
             "owner@comma.test",
             "peer@co.test"
           ]

    assert length(StationTaskIndex.list_group(@group)) == 6

    # Personal Comma client list_for_members/1 returns zero still.fail rows.
    assert [] == StationTaskIndex.list_for_members(@group)
  end

  test "borrowers see their participation, not the lending device owner's alias" do
    {:ok, source} = SalixStore.StillfailStations.ensure(@tenant, @other_group, "loan")
    {:ok, _} = SalixStore.StillfailStations.link_shared(@tenant, @group, @other_group, "loan")
    email = "lin@example.com"

    rows =
      for {status, i} <- Enum.with_index(~w(done archived cancelled), 1) do
        row(status, i, %{"status" => status, "participants" => [email]})
      end

    rows =
      rows ++
        [
          row("alias", 4, %{"created_by" => "other@example.com"}),
          row("expired", 5, %{"waits_for" => [email], "last_activity_at" => 1_999}),
          row("waiting", 6, %{"waits_for" => [email]})
        ]

    assert {:ok, _} =
             StationTaskIndex.apply_page(source, "loan", page("loan1", rows, reset: true))

    result =
      StationTaskIndex.list_for_owner(@group, email, 2, %{"loan" => "other@example.com"},
        since: DateTime.from_unix!(2)
      )

    assert Enum.map(result, & &1.thread) == ["waiting", "done"]
  end

  test "list_for_owner/4 pushes ownership filter into SQL across active Comma and still.fail stations" do
    {:ok, comma_st, _} = Stations.admit(@tenant, @group, id(10))
    {:ok, sf_a} = SalixStore.StillfailStations.ensure(@tenant, @group, "dev_sf_owner")
    {:ok, sf_revoked} = SalixStore.StillfailStations.ensure(@tenant, @group, "dev_sf_revoked")

    {:ok, sf_other_group} =
      SalixStore.StillfailStations.ensure(@tenant, @other_group, "dev_sf_og")

    assert {:ok, _} =
             StationTaskIndex.apply_page(
               comma_st,
               "dev_comma",
               page(
                 "c1",
                 [
                   row("comma-own", 1, %{
                     "last_activity_at" => 5_000,
                     "created_by" => "  Owner@Comma.Test "
                   }),
                   row("comma-peer", 2, %{
                     "last_activity_at" => 99_000,
                     "created_by" => "peer@co.test"
                   })
                 ],
                 reset: true
               )
             )

    # 15 newer teammate rows would crowd out limit=5 if filtering happened post-LIMIT.
    peer_flood =
      for i <- 1..15 do
        row("peer-#{i}", i, %{
          "last_activity_at" => 50_000 + i,
          "created_by" => "teammate@co.test",
          "url" => "https://still.fail/c/peer-#{i}"
        })
      end

    owner_sf_rows = [
      row("sf-own-comma-email", 20, %{
        "last_activity_at" => 6_000,
        "created_by" => "owner@comma.test",
        "url" => "https://still.fail/c/sf-own-comma"
      }),
      row("sf-own-alias", 21, %{
        "last_activity_at" => 7_000,
        "created_by" => "  Personal@Stillfail.Test ",
        "url" => "https://still.fail/c/sf-own-alias"
      }),
      row("sf-nil-creator", 22, %{
        "last_activity_at" => 80_000,
        "created_by" => nil,
        "url" => "https://still.fail/c/sf-nil"
      })
    ]

    assert {:ok, _} =
             StationTaskIndex.apply_page(
               sf_a,
               "dev_sf_owner",
               page("s1", peer_flood ++ owner_sf_rows, reset: true)
             )

    assert {:ok, _} =
             StationTaskIndex.apply_page(
               sf_revoked,
               "dev_sf_revoked",
               page(
                 "r1",
                 [
                   row("sf-revoked-own", 1, %{
                     "last_activity_at" => 90_000,
                     "created_by" => "owner@comma.test"
                   })
                 ],
                 reset: true
               )
             )

    assert :ok = SalixStore.StillfailStations.remove("dev_sf_revoked")

    assert {:ok, _} =
             StationTaskIndex.apply_page(
               sf_other_group,
               "dev_sf_og",
               page(
                 "o1",
                 [
                   row("sf-other-group-own", 1, %{
                     "last_activity_at" => 95_000,
                     "created_by" => "owner@comma.test"
                   })
                 ],
                 reset: true
               )
             )

    device_emails = %{"dev_sf_owner" => "personal@stillfail.test"}
    rows = StationTaskIndex.list_for_owner(@group, "Owner@Comma.Test", 5, device_emails)
    assert Enum.map(rows, & &1.thread) == ["sf-own-alias", "sf-own-comma-email", "comma-own"]

    # Without device alias, only direct owner_email rows match.
    strict = StationTaskIndex.list_for_owner(@group, "owner@comma.test", 5)
    assert Enum.map(strict, & &1.thread) == ["sf-own-comma-email", "comma-own"]

    # Fail-closed on blank/nil owner email.
    assert [] == StationTaskIndex.list_for_owner(@group, nil, 5, device_emails)
    assert [] == StationTaskIndex.list_for_owner(@group, "   ", 5, device_emails)

    # Client Comma Tasks list still excludes still.fail rows.
    member_threads = StationTaskIndex.list_for_members(@group) |> Enum.map(& &1.thread)
    refute "sf-own-alias" in member_threads
    refute "sf-own-comma-email" in member_threads
    assert "comma-own" in member_threads
  end

  test "removing a station, moving it or replacing the Cloud VM station deletes its rows" do
    {:ok, _} = apply_page(page("e1", [row("EMBER/1", 1)], reset: true))
    assert :ok = Stations.remove(@tenant, @group, id(1))
    assert rows() == %{}
    assert {:error, :not_found} = Stations.remove(@tenant, @group, id(1))

    # Back afresh: Salix holds nothing of it, so it sends a reset.
    {:ok, station, nil} = Stations.admit(@tenant, @group, id(1))
    assert StationTaskIndex.held(station) == %{"epoch" => nil, "through" => 0}
    {:ok, _} = apply_page(page("e1", [row("EMBER/1", 1)], reset: true))

    {:ok, moved, {@tenant, @group}} = Stations.admit(@tenant, @other_group, id(1))
    assert rows() == %{}
    assert StationTaskIndex.held(moved) == %{"epoch" => nil, "through" => 0}

    {:ok, _vm, nil} = Stations.place_cloud_station(@tenant, @group, id(2), nil, nil)
    {:ok, vm} = Stations.active_station(id(2))

    {:ok, _} =
      StationTaskIndex.apply_page(vm, "dev_vm", page("e1", [row("EMBER/1", 1)], reset: true))

    assert map_size(rows(id(2))) == 1

    {:ok, _vm, replaced} = Stations.place_cloud_station(@tenant, @group, id(3), id(2), nil)
    assert replaced == id(2)
    assert rows(id(2)) == %{}
  end

  test "list_group/3, page_group/2 and get/4 include owned unenrolled desktop devices and exclude removed enrolled stations" do
    desktop_station = id(40)
    desktop_device = "dev_desktop_owner"

    assert {:ok, %{"epoch" => "d1", "through" => 1}} =
             StationTaskIndex.apply_device_page(
               %{
                 tenant_id: @tenant,
                 group_id: @group,
                 station_id: desktop_station,
                 device_id: desktop_device
               },
               %{"epoch" => nil, "through" => 0},
               page("d1", [row("EMBER/desktop", 1, %{"last_activity_at" => 9_000})], reset: true)
             )

    # Without owned_device_ids (or with another person's device), unenrolled desktop rows stay hidden.
    assert StationTaskIndex.unenrolled_device_ids(@group) == [desktop_device]
    assert StationTaskIndex.list_group(@group) == []
    assert StationTaskIndex.list_group(@group, 50, ["dev_someone_else"]) == []
    assert {[], false} == StationTaskIndex.page_group(@group, limit: 10)

    assert {[], false} ==
             StationTaskIndex.page_group(@group,
               limit: 10,
               owned_device_ids: ["dev_someone_else"]
             )

    assert is_nil(StationTaskIndex.get(@group, desktop_station, "EMBER/desktop"))

    assert is_nil(
             StationTaskIndex.get(@group, desktop_station, "EMBER/desktop", ["dev_someone_else"])
           )

    # With the owner's device id, list_group, page_group and get include the desktop Task.
    assert [%{station_id: ^desktop_station, thread: "EMBER/desktop", device_id: ^desktop_device}] =
             StationTaskIndex.list_group(@group, 50, [desktop_device])

    assert {[%{station_id: ^desktop_station, thread: "EMBER/desktop"}], false} =
             StationTaskIndex.page_group(@group, limit: 10, owned_device_ids: [desktop_device])

    assert {[], false} ==
             StationTaskIndex.page_group(@group,
               limit: 10,
               source: "stillfail",
               owned_device_ids: [desktop_device]
             )

    assert %Row{station_id: ^desktop_station, thread: "EMBER/desktop", device_id: ^desktop_device} =
             StationTaskIndex.get(@group, desktop_station, "EMBER/desktop", [desktop_device])

    # A removed enrolled station must never fall back to the unenrolled device branch even if a
    # row stamped with an owned device_id exists for it.
    removed_station = id(41)
    {:ok, _removed, nil} = Stations.admit(@tenant, @group, removed_station)
    assert :ok = Stations.remove(@tenant, @group, removed_station)

    now = SystemsClock.timestamp(:utc_datetime_usec)

    Repo.insert_all(Row, [
      %{
        station_id: removed_station,
        thread: "EMBER/removed",
        tenant_id: @tenant,
        group_id: @group,
        device_id: desktop_device,
        task: "EMBER/removed",
        title: "Stale removed row",
        status: "done",
        created_at: 1_000,
        last_activity_at: 10_000,
        rev: 1,
        inserted_at: now,
        updated_at: now
      }
    ])

    assert [%{station_id: ^desktop_station, thread: "EMBER/desktop"}] =
             StationTaskIndex.list_group(@group, 50, [desktop_device])

    assert {[%{station_id: ^desktop_station, thread: "EMBER/desktop"}], false} =
             StationTaskIndex.page_group(@group, limit: 10, owned_device_ids: [desktop_device])

    assert is_nil(
             StationTaskIndex.get(@group, removed_station, "EMBER/removed", [desktop_device])
           )

    # A removed enrolled station's rows are not an unenrolled computer's.
    assert StationTaskIndex.unenrolled_device_ids(@group) == [desktop_device]
  end
end
