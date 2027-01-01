defmodule Salix.Drive.FilesTest do
  require SystemsClock
  use SystemsClock.Case, async: false
  import Plug.Conn

  alias Salix.Drive.{Files, Handle}

  @drive %Handle{
    group_id: "grp_1",
    base_url: "http://sync.test",
    org_slug: "comma-x",
    network: "default",
    space: "comma-drive",
    token: "synch_token",
    req_options: [plug: {Req.Test, Salix.Drive.Files}]
  }

  @base "/api/orgs/comma-x/networks/default/browse"

  setup do
    SystemsClock.manual(drive: true)
    on_exit(&SystemsClock.reset/0)
    :ok
  end

  defp entry(name, kind, size) do
    %{
      "name" => name,
      "path" => name,
      "kind" => kind,
      "size" => size,
      "mtime_ns" => 1_756_800_000_000_000_000,
      "versions" => 1,
      "origin" => "laptop@default.comma-x.sync.test",
      "root" => "abc",
      "all" => []
    }
  end

  defp query(conn), do: URI.decode_query(conn.query_string)

  describe "classify/2" do
    test "maps the file route's plain-text refusals and the JSON ones alike" do
      assert Files.classify(409, "hosting-disabled: the network is not cloud-hosted") ==
               :hosting_disabled

      assert Files.classify(409, %{"error" => %{"code" => "browse-disabled"}}) ==
               :browse_disabled

      assert Files.classify(409, "file browsing is not enabled") == :browse_disabled

      assert Files.classify(503, "no-cloud-attached: hosting may still be provisioning") ==
               :no_cloud_attached

      assert Files.classify(503, %{"error" => %{"code" => "no-device-attached"}}) ==
               :no_device_attached

      assert Files.classify(404, "not_found") == :not_found
      assert Files.classify(412, "precondition: If-Match did not hold") == :precondition
      assert Files.classify(413, "too-large") == :too_large
      assert Files.classify(507, "over-budget") == :over_budget
      assert Files.classify(401, %{}) == :auth
      assert Files.classify(429, "too-many-writes") == {:retryable, {:status, 429}}
      assert Files.classify(500, "internal: boom") == {:retryable, {:status, 500}}

      assert Files.classify(400, %{"error" => %{"code" => "bad_request"}}) ==
               {:invalid, {:bad_request, "bad_request"}}
    end
  end

  defp browse_status(conn, devices) do
    Req.Test.json(conn, %{
      "enabled" => true,
      "devices" => devices,
      "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
    })
  end

  defp device(name, spaces) do
    %{"device" => name, "origin" => name <> "@default.comma-x.sync.test", "spaces" => spaces}
  end

  describe "which view a read gets" do
    @cloud_origin "cloud-1@default.comma-x.sync.test"
    @device_origin "win-1@default.comma-x.sync.test"
    @older 1_000
    @newer 2_000

    defp two_holders(conn) do
      browse_status(conn, [
        device("win-1", ["comma-drive"]),
        device("cloud-1", ["comma-drive"])
      ])
    end

    defp versions_at(conn, nil), do: Req.Test.json(conn, %{"versions" => []})

    defp versions_at(conn, mtime_ns) do
      Req.Test.json(conn, %{
        "versions" => [%{"root" => "r", "kind" => "file", "mtime_ns" => mtime_ns}]
      })
    end

    # A device at `local` and `cloud-1` at `hosted`, each serving its own bytes.
    # nil is a view without the file.
    defp two_views(local, hosted) do
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        hosted? = query(conn)["origin"] == @cloud_origin
        mtime_ns = if hosted?, do: hosted, else: local

        case conn.request_path do
          @base ->
            two_holders(conn)

          @base <> "/stat" ->
            versions_at(conn, mtime_ns)

          @base <> "/file" when is_nil(mtime_ns) ->
            send_resp(conn, 404, "not_found: no such path")

          @base <> "/file" ->
            send_resp(conn, 200, if(hosted?, do: "from cloud", else: "from device"))

          @base <> "/ls" ->
            entries =
              if mtime_ns,
                do: [Map.put(entry("a.md", "file", 1), "mtime_ns", mtime_ns) |> tag(hosted?)],
                else: []

            Req.Test.json(conn, %{"entries" => entries, "cursor" => ""})
        end
      end)
    end

    defp tag(entry, true), do: Map.put(entry, "origin", @cloud_origin)
    defp tag(entry, false), do: entry

    test "a write the device has not synced is read from the hosted replica" do
      two_views(nil, @newer)

      assert {:ok, "from cloud", false} = Files.read(@drive, "a.md", 1024)
      assert {:ok, stream, _size} = Files.stream(@drive, "a.md")
      assert IO.iodata_to_binary(Enum.to_list(stream)) == "from cloud"
      assert {:ok, [%{origin: @cloud_origin}]} = Files.list(@drive, "")
    end

    test "an overwrite the device has not synced is read from the hosted replica" do
      two_views(@older, @newer)

      assert {:ok, "from cloud", false} = Files.read(@drive, "a.md", 1024)
      assert {:ok, [%{mtime_ns: @newer, origin: @cloud_origin}]} = Files.list(@drive, "")
    end

    test "a file on the device is read there when the hosted replica has none" do
      two_views(@newer, nil)

      assert {:ok, "from device", false} = Files.read(@drive, "a.md", 1024)
      assert {:ok, [%{mtime_ns: @newer}]} = Files.list(@drive, "")
    end

    test "a version strictly newer on the device is read there, while equal mtime prefers hosted" do
      two_views(@newer, @older)
      assert {:ok, "from device", false} = Files.read(@drive, "a.md", 1024)

      two_views(@newer, @newer)
      assert {:ok, "from cloud", false} = Files.read(@drive, "a.md", 1024)
    end

    test "a device tombstone is not resurrected by a stale hosted copy in list or read" do
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        hosted? = query(conn)["origin"] == @cloud_origin

        case conn.request_path do
          @base ->
            two_holders(conn)

          @base <> "/ls" when hosted? ->
            # Hosted still holds the old device-origin file (not cloud-1's own write).
            stale =
              entry("deleted.md", "file", 10)
              |> Map.put("mtime_ns", @newer)
              |> Map.put("origin", "win-1@default.comma-x.sync.test")

            Req.Test.json(conn, %{"entries" => [stale], "cursor" => ""})

          @base <> "/ls" ->
            tombstone =
              entry("deleted.md", "tombstone", 0)
              |> Map.put("mtime_ns", 0)
              |> Map.put("origin", "win-1@default.comma-x.sync.test")

            Req.Test.json(conn, %{"entries" => [tombstone], "cursor" => ""})

          @base <> "/stat" when hosted? ->
            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "old-root",
                  "kind" => "file",
                  "mtime_ns" => @newer,
                  "attestors" => ["win-1@default.comma-x.sync.test"]
                }
              ]
            })

          @base <> "/stat" ->
            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "tomb-root",
                  "kind" => "tombstone",
                  "mtime_ns" => 0,
                  "attestors" => [@device_origin]
                }
              ]
            })

          @base <> "/file" ->
            flunk("should not download bytes of a deleted tombstone")
        end
      end)

      assert {:ok, [%{path: "deleted.md", kind: "tombstone"}]} = Files.list(@drive, "")
      assert {:error, :not_found} = Files.read(@drive, "deleted.md", 1024)
    end

    test "a strictly newer independent hosted write beats a device tombstone" do
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        hosted? = query(conn)["origin"] == @cloud_origin

        case conn.request_path do
          @base ->
            two_holders(conn)

          @base <> "/ls" when hosted? ->
            hosted_new =
              entry("recreated.md", "file", 5)
              |> Map.put("mtime_ns", @newer)
              |> Map.put("origin", @cloud_origin)

            Req.Test.json(conn, %{"entries" => [hosted_new], "cursor" => ""})

          @base <> "/ls" ->
            tombstone =
              entry("recreated.md", "tombstone", 0)
              |> Map.put("mtime_ns", @older)
              |> Map.put("origin", "win-1@default.comma-x.sync.test")

            Req.Test.json(conn, %{"entries" => [tombstone], "cursor" => ""})

          @base <> "/stat" when hosted? ->
            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "new-cloud-root",
                  "kind" => "file",
                  "mtime_ns" => @newer,
                  "attestors" => [@cloud_origin]
                }
              ]
            })

          @base <> "/stat" ->
            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "tomb-root",
                  "kind" => "tombstone",
                  "mtime_ns" => @older,
                  "attestors" => ["win-1@default.comma-x.sync.test"]
                }
              ]
            })

          @base <> "/file" when hosted? ->
            send_resp(conn, 200, "fresh")
        end
      end)

      assert {:ok, [%{path: "recreated.md", kind: "file", origin: @cloud_origin}]} =
               Files.list(@drive, "")

      assert {:ok, "fresh", false} = Files.read(@drive, "recreated.md", 1024)
    end

    test "list/3 with pre-resolved hosted_reader avoids N+1 GET /browse requests" do
      counter = :atomics.new(1, [])

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case conn.request_path do
          @base ->
            :atomics.add(counter, 1, 1)
            two_holders(conn)

          @base <> "/ls" ->
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})
        end
      end)

      reader = Files.resolve_hosted_reader(@drive)
      assert {:ok, @cloud_origin} = reader
      assert {:ok, []} = Files.list(@drive, "", hosted_reader: reader)
      assert {:ok, []} = Files.list(@drive, "a", hosted_reader: reader)
      assert {:ok, []} = Files.list(@drive, "b", hosted_reader: reader)
      assert :atomics.get(counter, 1) == 1
    end

    test "new_walk_opts trips a failing view after one error across a multi-directory walk" do
      subdirs = for i <- 1..8, do: "sub_#{i}"

      for failing_side <- [:hosted, :local] do
        local_calls = :atomics.new(1, [])
        hosted_calls = :atomics.new(1, [])

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          hosted? = query(conn)["origin"] == @cloud_origin
          path = query(conn)["path"]

          case conn.request_path do
            @base ->
              two_holders(conn)

            @base <> "/ls" ->
              if hosted?,
                do: :atomics.add(hosted_calls, 1, 1),
                else: :atomics.add(local_calls, 1, 1)

              cond do
                failing_side == :hosted and hosted? ->
                  send_resp(conn, 503, "daemon timeout")

                failing_side == :local and not hosted? ->
                  Req.Test.transport_error(conn, :timeout)

                path == "" ->
                  Req.Test.json(conn, %{
                    "entries" => Enum.map(subdirs, &entry(&1, "dir", 0)),
                    "cursor" => ""
                  })

                true ->
                  Req.Test.json(conn, %{
                    "entries" => [entry(path <> "/file.txt", "file", 3)],
                    "cursor" => ""
                  })
              end
          end
        end)

        walk_opts = Files.new_walk_opts(@drive)
        assert {:ok, root_entries} = Files.list(@drive, "", walk_opts)
        assert length(root_entries) == 8

        for dir <- subdirs do
          assert {:ok, [%{name: ^dir <> "/file.txt"}]} = Files.list(@drive, dir, walk_opts)
        end

        if failing_side == :hosted do
          assert :atomics.get(hosted_calls, 1) == 2
          assert :atomics.get(local_calls, 1) == 9
        else
          assert :atomics.get(local_calls, 1) == 2
          assert :atomics.get(hosted_calls, 1) == 9
        end
      end
    end

    test "new_walk_opts stops listing once monotonic walk deadline is reached and clamps dual-view receive_timeout" do
      ls_calls = :atomics.new(1, [])
      test_pid = SystemsRuntime.Proc.self()

      adapter = fn req ->
        path = req.url.path
        params = URI.decode_query(req.url.query || "")

        case path do
          @base ->
            resp =
              Req.Response.json(%{
                "browse_enabled" => true,
                "devices" => [
                  device("cloud-1", ["comma-drive"]),
                  device("win-1", ["comma-drive"])
                ],
                "writes" => %{"device" => "cloud-1"}
              })

            {req, resp}

          @base <> "/ls" ->
            :atomics.add(ls_calls, 1, 1)

            SystemsRuntime.Proc.send(
              test_pid,
              {:ls_timeout, params["origin"], req.options[:receive_timeout]}
            )

            if params["path"] == "expire" and params["origin"] == @device_origin do
              SystemsClock.advance(60)
            end

            if params["path"] == "timeout" and params["origin"] == @device_origin do
              SystemsClock.advance(60)
              {req, %Req.TransportError{reason: :timeout}}
            else
              {req,
               Req.Response.json(%{"entries" => [entry("a.txt", "file", 1)], "cursor" => ""})}
            end
        end
      end

      clamped_drive = %{@drive | req_options: [adapter: adapter]}

      # With a 15s walk budget and healthy hosted view, dual-view local request is capped at 5_000ms.
      long_opts = Files.new_walk_opts(clamped_drive, walk_timeout: 15_000)
      assert {:ok, _} = Files.list(clamped_drive, "ok", long_opts)
      assert_received {:ls_timeout, @device_origin, local_timeout_ms}
      assert_received {:ls_timeout, @cloud_origin, hosted_timeout_ms}
      assert is_integer(local_timeout_ms) and local_timeout_ms > 0 and local_timeout_ms <= 5_000

      assert is_integer(hosted_timeout_ms) and hosted_timeout_ms > 0 and
               hosted_timeout_ms <= 5_000

      # With a 50ms walk budget, local request timeout is clamped to <= 50ms and advancing
      # SystemsClock past the deadline stops the walk with :walk_timeout.
      :atomics.put(ls_calls, 1, 0)
      short_opts = Files.new_walk_opts(clamped_drive, walk_timeout: 50)

      assert {:error, {:retryable, :walk_timeout}} =
               Files.list(clamped_drive, "expire", short_opts)

      assert_received {:ls_timeout, @device_origin, clamped_ms}
      assert is_integer(clamped_ms) and clamped_ms > 0 and clamped_ms <= 50
      calls_after_expire = :atomics.get(ls_calls, 1)
      assert calls_after_expire in 1..2

      # Subsequent directory immediately returns :walk_timeout without issuing any new request.
      assert {:error, {:retryable, :walk_timeout}} = Files.list(clamped_drive, "sub", short_opts)
      assert :atomics.get(ls_calls, 1) == calls_after_expire

      # A transport :timeout that completes after deadline_ms maps directly to :walk_timeout.
      timeout_opts = Files.new_walk_opts(clamped_drive, walk_timeout: 50)

      assert {:error, {:retryable, :walk_timeout}} =
               Files.list(clamped_drive, "timeout", timeout_opts)
    end

    test "read_with_etag prefers x-synch-root header, supports strong ETag fallback, and drives If-Match write" do
      test_pid = SystemsRuntime.Proc.self()

      Req.Test.stub(Salix.Drive.Files, fn
        %{request_path: @base} = conn ->
          browse_status(conn, [])

        %{method: "GET", request_path: @base <> "/file"} = conn ->
          case query(conn)["path"] do
            "synch-root.txt" ->
              conn
              |> put_resp_header("x-synch-root", "blake3-hex-root-v1")
              |> send_resp(200, "hello")

            "with-etag.txt" ->
              conn
              |> put_resp_header("etag", ~s("root-from-etag"))
              |> send_resp(200, "hello")

            "weak-etag.txt" ->
              conn
              |> put_resp_header("etag", ~s(W/"weak-root"))
              |> send_resp(200, "weak")

            "bare-etag.txt" ->
              conn
              |> put_resp_header("etag", "unquoted-root")
              |> send_resp(200, "bare")

            "multi-etag.txt" ->
              conn
              |> put_resp_header("etag", ~s("r1", "r2"))
              |> send_resp(200, "multi")

            "no-etag.txt" ->
              send_resp(conn, 200, "world")
          end

        %{method: "PUT", request_path: @base <> "/file"} = conn ->
          SystemsRuntime.Proc.send(test_pid, {:put_if_match, get_req_header(conn, "if-match")})
          Req.Test.json(conn, %{"root" => "blake3-hex-root-v2", "size" => 7, "seq" => 2})

        %{request_path: @base <> "/stat"} ->
          flunk("read_with_etag must not fall back to a post-read browse/stat")
      end)

      assert {:ok, "hello", false, "blake3-hex-root-v1"} =
               Files.read_with_etag(@drive, "synch-root.txt", 1024)

      assert {:ok, %{root: "blake3-hex-root-v2"}} =
               Files.write(@drive, "synch-root.txt", "updated", 7, if_match: "blake3-hex-root-v1")

      assert_received {:put_if_match, [~s("blake3-hex-root-v1")]}

      assert {:ok, "hello", false, "root-from-etag"} =
               Files.read_with_etag(@drive, "with-etag.txt", 1024)

      assert {:ok, "weak", false, nil} =
               Files.read_with_etag(@drive, "weak-etag.txt", 1024)

      assert {:ok, "bare", false, nil} =
               Files.read_with_etag(@drive, "bare-etag.txt", 1024)

      assert {:ok, "multi", false, nil} =
               Files.read_with_etag(@drive, "multi-etag.txt", 1024)

      assert {:ok, "world", false, nil} =
               Files.read_with_etag(@drive, "no-etag.txt", 1024)
    end

    test "browse/stat ascending versions pick the newest (tail) live version across single and dual views" do
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case {conn.request_path, query(conn)["path"]} do
          {@base, _} ->
            browse_status(conn, [device("cloud-1", ["comma-drive"])])

          {@base <> "/stat", "multi.md"} ->
            Req.Test.json(conn, %{
              "versions" => [
                %{"root" => "v1", "kind" => "file", "size" => 1, "mtime_ns" => 100},
                %{"root" => "v2", "kind" => "file", "size" => 2, "mtime_ns" => 200}
              ]
            })

          {@base <> "/stat", "tomb-then-live.md"} ->
            Req.Test.json(conn, %{
              "versions" => [
                %{"root" => "t0", "kind" => "tombstone", "size" => 0, "mtime_ns" => 50},
                %{"root" => "v2", "kind" => "file", "size" => 2, "mtime_ns" => 200}
              ]
            })
        end
      end)

      assert {:ok, %{root: "v2", mtime_ns: 200}} = Files.effective_stat(@drive, "multi.md")

      assert {:ok, %{root: "v2", mtime_ns: 200}} =
               Files.effective_stat(@drive, "tomb-then-live.md")
    end

    test "dual view pins device_origin explicitly even when cloud-1 is listed first in /browse" do
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        # Simulate real browse_api.gleam:635: empty origin routes to List.first(devices) == cloud-1.
        origin =
          case query(conn)["origin"] do
            nil -> @cloud_origin
            "" -> @cloud_origin
            other -> other
          end

        case {conn.request_path, origin} do
          {@base, _} ->
            browse_status(conn, [
              device("cloud-1", ["comma-drive"]),
              device("win-1", ["comma-drive"])
            ])

          {@base <> "/ls", @cloud_origin} ->
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

          {@base <> "/ls", @device_origin} ->
            local_only =
              entry("unsynced.md", "file", 11)
              |> Map.put("mtime_ns", @newer)
              |> Map.put("origin", @device_origin)

            Req.Test.json(conn, %{"entries" => [local_only], "cursor" => ""})

          {@base <> "/stat", @cloud_origin} ->
            Req.Test.json(conn, %{"versions" => []})

          {@base <> "/stat", @device_origin} ->
            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "local-root",
                  "kind" => "file",
                  "size" => 11,
                  "mtime_ns" => @newer,
                  "attestors" => [@device_origin]
                }
              ]
            })

          {@base <> "/file", @device_origin} ->
            send_resp(conn, 200, "local-bytes")

          {@base <> "/file", @cloud_origin} ->
            send_resp(conn, 404, "not_found")
        end
      end)

      assert {:ok, [%{path: "unsynced.md", origin: @device_origin}]} = Files.list(@drive, "")

      assert {:ok, %{root: "local-root", size: 11}} =
               Files.effective_stat(@drive, "unsynced.md")

      assert {:ok, "local-bytes", false} = Files.read(@drive, "unsynced.md", 1024)
    end

    test "real browse/ls omission drops stale device-origin hosted entries while preserving cloud and third-device entries and mtime_ns 0 tombstones" do
      other_origin = "mac-2@default.comma-x.sync.test"

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        origin = query(conn)["origin"]

        case {conn.request_path, query(conn)["path"], origin} do
          {@base, _, _} ->
            two_holders(conn)

          # win-1 omitted gone.md (real attach.rs omits tombstones) and has mtime_ns: 0 tombstone for recreated.md
          {@base <> "/ls", "", @device_origin} ->
            tomb =
              entry("recreated.md", "tombstone", 0)
              |> Map.put("mtime_ns", 0)
              |> Map.put("origin", @device_origin)

            Req.Test.json(conn, %{"entries" => [tomb], "cursor" => ""})

          {@base <> "/ls", "", @cloud_origin} ->
            stale_gone =
              entry("gone.md", "file", 5)
              |> Map.put("mtime_ns", @newer)
              |> Map.put("origin", @device_origin)

            cloud_new =
              entry("cloud_new.md", "file", 6)
              |> Map.put("mtime_ns", @newer)
              |> Map.put("origin", @cloud_origin)

            other_mac =
              entry("other_mac.md", "file", 7)
              |> Map.put("mtime_ns", @older)
              |> Map.put("origin", other_origin)

            recreated =
              entry("recreated.md", "file", 8)
              |> Map.put("mtime_ns", 100)
              |> Map.put("origin", @cloud_origin)

            Req.Test.json(conn, %{
              "entries" => [stale_gone, cloud_new, other_mac, recreated],
              "cursor" => ""
            })

          {@base <> "/stat", "other_mac.md", @device_origin} ->
            send_resp(conn, 404, "not_found")

          {@base <> "/stat", "gone.md", @device_origin} ->
            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "t-gone",
                  "kind" => "tombstone",
                  "mtime_ns" => 0,
                  "attestors" => [@device_origin]
                }
              ]
            })

          {@base <> "/stat", "gone.md", @cloud_origin} ->
            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "old-gone",
                  "kind" => "file",
                  "mtime_ns" => @newer,
                  "attestors" => [@device_origin]
                }
              ]
            })

          {@base <> "/stat", "recreated.md", @device_origin} ->
            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "t-zero",
                  "kind" => "tombstone",
                  "mtime_ns" => 0,
                  "attestors" => [@device_origin]
                }
              ]
            })

          {@base <> "/stat", "recreated.md", @cloud_origin} ->
            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "cloud-recreated",
                  "kind" => "file",
                  "size" => 8,
                  "mtime_ns" => 100,
                  "attestors" => [@cloud_origin]
                }
              ]
            })

          {@base <> "/file", "recreated.md", @cloud_origin} ->
            send_resp(conn, 200, "reborn!!")
        end
      end)

      assert {:ok, entries} = Files.list(@drive, "")
      paths = Enum.map(entries, & &1.path)
      refute "gone.md" in paths
      assert "cloud_new.md" in paths
      assert "other_mac.md" in paths
      assert Enum.find(entries, &(&1.path == "recreated.md")).kind == "file"

      assert {:error, :not_found} = Files.read(@drive, "gone.md", 1024)
      assert {:ok, %{root: "cloud-recreated"}} = Files.effective_stat(@drive, "recreated.md")
      assert {:ok, "reborn!!", false} = Files.read(@drive, "recreated.md", 1024)
    end

    test "tripped walk view preserves fallback error when surviving view returns 404 on a sibling directory" do
      for failing_side <- [:local, :hosted] do
        tripped_calls = :atomics.new(1, [])

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]
          path = query(conn)["path"]

          is_failing? =
            (failing_side == :local and origin == @device_origin) or
              (failing_side == :hosted and origin == @cloud_origin)

          case {conn.request_path, path} do
            {@base, _} ->
              two_holders(conn)

            {@base <> "/ls", ""} ->
              Req.Test.json(conn, %{
                "entries" => [entry("a", "dir", 0), entry("b", "dir", 0)],
                "cursor" => ""
              })

            {@base <> "/ls", "a"} ->
              if is_failing? do
                :atomics.add(tripped_calls, 1, 1)
                Req.Test.transport_error(conn, :timeout)
              else
                Req.Test.json(conn, %{"entries" => [entry("a/ok.txt", "file", 2)], "cursor" => ""})
              end

            {@base <> "/ls", "b"} ->
              if is_failing? do
                :atomics.add(tripped_calls, 1, 1)
                flunk("tripped side must not be called again on sibling directory b")
              else
                send_resp(conn, 404, "not_found")
              end
          end
        end)

        walk_opts = Files.new_walk_opts(@drive)
        assert {:ok, _} = Files.list(@drive, "", walk_opts)
        assert {:ok, [%{path: "a/ok.txt"}]} = Files.list(@drive, "a", walk_opts)
        assert {:error, {:retryable, :timeout}} = Files.list(@drive, "b", walk_opts)
        assert :atomics.get(tripped_calls, 1) == 2
      end
    end

    test "metadata GET /browse and GET /browse/ls retry once on transient 500 or transport :closed without tripping walk slot" do
      for {failure_target, failure_kind} <- [
            {:browse, :status_500},
            {:ls, :status_500},
            {:ls, :closed}
          ] do
        browse_attempts = :atomics.new(1, [])
        device_ls_root_attempts = :atomics.new(1, [])
        device_ls_sub_attempts = :atomics.new(1, [])

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]
          path = query(conn)["path"]

          case conn.request_path do
            @base ->
              n = :atomics.add_get(browse_attempts, 1, 1)

              if failure_target == :browse and n == 1 do
                send_resp(conn, 500, "database unavailable")
              else
                two_holders(conn)
              end

            @base <> "/ls" when origin == @device_origin and path == "" ->
              n = :atomics.add_get(device_ls_root_attempts, 1, 1)

              if failure_target == :ls and n == 1 do
                case failure_kind do
                  :status_500 -> send_resp(conn, 500, "database unavailable")
                  :closed -> Req.Test.transport_error(conn, :closed)
                end
              else
                Req.Test.json(conn, %{
                  "entries" => [entry("sub", "dir", 0), entry("hello.md", "file", 5)],
                  "cursor" => ""
                })
              end

            @base <> "/ls" when origin == @device_origin and path == "sub" ->
              :atomics.add(device_ls_sub_attempts, 1, 1)
              Req.Test.json(conn, %{"entries" => [entry("sub/a.md", "file", 3)], "cursor" => ""})

            @base <> "/ls" when path == "" ->
              Req.Test.json(conn, %{
                "entries" => [entry("sub", "dir", 0), entry("hello.md", "file", 5)],
                "cursor" => ""
              })

            @base <> "/ls" when path == "sub" ->
              Req.Test.json(conn, %{"entries" => [entry("sub/a.md", "file", 3)], "cursor" => ""})
          end
        end)

        t0 = SystemsClock.monotonic_time(:millisecond)
        walk_opts = Files.new_walk_opts(@drive)
        assert {:ok, root_entries} = Files.list(@drive, "", walk_opts)
        assert Enum.map(root_entries, & &1.path) == ["hello.md", "sub"]
        assert {:ok, [%{path: "sub/a.md"}]} = Files.list(@drive, "sub", walk_opts)
        assert SystemsClock.monotonic_time(:millisecond) - t0 == 150

        if failure_target == :browse do
          assert :atomics.get(browse_attempts, 1) == 2
          assert :atomics.get(device_ls_root_attempts, 1) == 1
        else
          assert :atomics.get(browse_attempts, 1) == 1
          assert :atomics.get(device_ls_root_attempts, 1) == 2
        end

        # Transient recovery must not trip the walk slot for subsequent directories.
        assert :atomics.get(device_ls_sub_attempts, 1) == 1
      end
    end

    test "GET /browse/stat retries once on transient 502 and advances virtual clock by 150ms" do
      stat_attempts = :atomics.new(1, [])

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case conn.request_path do
          @base ->
            browse_status(conn, [])

          @base <> "/stat" ->
            case :atomics.add_get(stat_attempts, 1, 1) do
              1 ->
                send_resp(conn, 502, "bad gateway")

              2 ->
                Req.Test.json(conn, %{
                  "versions" => [
                    %{"root" => "v1", "kind" => "file", "size" => 4, "mtime_ns" => @newer}
                  ]
                })
            end
        end
      end)

      t0 = SystemsClock.monotonic_time(:millisecond)
      assert {:ok, %{root: "v1", size: 4}} = Files.effective_stat(@drive, "note.md")
      assert :atomics.get(stat_attempts, 1) == 2
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 150
    end

    test "deterministic 503 refusals and streaming/write browse/file routes never retry" do
      for {code, expected} <- [
            {"no-device-attached", :no_device_attached},
            {"no-cloud-attached", :no_cloud_attached}
          ] do
        browse_attempts = :atomics.new(1, [])
        ls_attempts = :atomics.new(1, [])

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          case conn.request_path do
            @base ->
              :atomics.add(browse_attempts, 1, 1)
              browse_status(conn, [])

            @base <> "/ls" ->
              :atomics.add(ls_attempts, 1, 1)

              conn
              |> put_status(503)
              |> Req.Test.json(%{"error" => %{"code" => code}})
          end
        end)

        t0 = SystemsClock.monotonic_time(:millisecond)
        assert {:error, ^expected} = Files.list(@drive, "")
        assert :atomics.get(browse_attempts, 1) == 1
        assert :atomics.get(ls_attempts, 1) == 1
        assert SystemsClock.monotonic_time(:millisecond) - t0 == 0
      end

      # Streaming GET /browse/file and PUT /browse/file never retry on 500.
      get_file_attempts = :atomics.new(1, [])
      put_file_attempts = :atomics.new(1, [])

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", @base} ->
            browse_status(conn, [])

          {"GET", @base <> "/file"} ->
            :atomics.add(get_file_attempts, 1, 1)
            send_resp(conn, 500, "internal: boom")

          {"PUT", @base <> "/file"} ->
            :atomics.add(put_file_attempts, 1, 1)
            send_resp(conn, 500, "internal: boom")
        end
      end)

      t0 = SystemsClock.monotonic_time(:millisecond)
      assert {:error, {:retryable, {:status, 500}}} = Files.read(@drive, "a.md", 1024)
      assert :atomics.get(get_file_attempts, 1) == 1
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 0

      t0 = SystemsClock.monotonic_time(:millisecond)
      assert {:error, {:retryable, {:status, 500}}} = Files.write(@drive, "a.md", "hi", 2)
      assert :atomics.get(put_file_attempts, 1) == 1
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 0
    end

    test "metadata retry clamps retry receive_timeout while keeping static connect_options and skips retry when budget is insufficient" do
      ls_attempts = :atomics.new(1, [])
      test_pid = SystemsRuntime.Proc.self()

      # 1) walk_timeout: 1_200 -> first 500 -> sleep 150ms -> retry receive_timeout clamped to 1_050ms,
      #    connect_options stays static [timeout: 5_000], and retry: false is forced even if req_options sets retry: :transient.
      retry_adapter = fn req ->
        case req.url.path do
          @base ->
            {req,
             Req.Response.json(%{
               "enabled" => true,
               "devices" => [],
               "writes" => %{"enabled" => false, "attached" => false, "device" => ""}
             })}

          @base <> "/ls" ->
            n = :atomics.add_get(ls_attempts, 1, 1)

            SystemsRuntime.Proc.send(
              test_pid,
              {:ls_attempt, n, req.options[:receive_timeout], req.options[:connect_options],
               req.options[:retry]}
            )

            if n == 1 do
              {req, %Req.Response{status: 500, body: "database unavailable"}}
            else
              {req,
               Req.Response.json(%{"entries" => [entry("ok.txt", "file", 2)], "cursor" => ""})}
            end
        end
      end

      retry_drive = %{
        @drive
        | req_options: [adapter: retry_adapter, receive_timeout: 30_000, retry: :transient]
      }

      walk_opts = Files.new_walk_opts(retry_drive, walk_timeout: 1_200)
      t0 = SystemsClock.monotonic_time(:millisecond)
      assert {:ok, [%{path: "ok.txt"}]} = Files.list(retry_drive, "", walk_opts)
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 150
      assert_received {:ls_attempt, 1, 1_200, [timeout: 5_000], false}
      assert_received {:ls_attempt, 2, 1_050, [timeout: 5_000], false}

      # 2) Tight walk_timeout: 1_000 -> skips retry immediately (0ms) with static connect_options.
      :atomics.put(ls_attempts, 1, 0)

      tight_adapter = fn req ->
        case req.url.path do
          @base ->
            {req,
             Req.Response.json(%{
               "enabled" => true,
               "devices" => [],
               "writes" => %{"enabled" => false, "attached" => false, "device" => ""}
             })}

          @base <> "/ls" ->
            :atomics.add(ls_attempts, 1, 1)

            SystemsRuntime.Proc.send(
              test_pid,
              {:tight_ls, req.options[:receive_timeout], req.options[:connect_options]}
            )

            {req, %Req.Response{status: 500, body: "database unavailable"}}
        end
      end

      budget_drive = %{@drive | req_options: [adapter: tight_adapter]}
      tight_opts = Files.new_walk_opts(budget_drive, walk_timeout: 1_000)

      t0 = SystemsClock.monotonic_time(:millisecond)
      assert {:error, {:retryable, {:status, 500}}} = Files.list(budget_drive, "", tight_opts)
      assert :atomics.get(ls_attempts, 1) == 1
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 0
      assert_received {:tight_ls, 1_000, [timeout: 5_000]}

      # 3) Slow first request consumes 1_100ms of a 1_100ms budget -> returns :walk_timeout with no 2nd attempt.
      :atomics.put(ls_attempts, 1, 0)

      slow_adapter = fn req ->
        case req.url.path do
          @base ->
            {req,
             Req.Response.json(%{
               "enabled" => true,
               "devices" => [],
               "writes" => %{"enabled" => false, "attached" => false, "device" => ""}
             })}

          @base <> "/ls" ->
            :atomics.add(ls_attempts, 1, 1)
            SystemsClock.sleep(1_100)
            {req, %Req.Response{status: 500, body: "database unavailable"}}
        end
      end

      slow_drive = %{@drive | req_options: [adapter: slow_adapter]}
      slow_opts = Files.new_walk_opts(slow_drive, walk_timeout: 1_100)

      assert {:error, {:retryable, :walk_timeout}} = Files.list(slow_drive, "", slow_opts)
      assert :atomics.get(ls_attempts, 1) == 1

      # 4) Slow 2nd retry attempt blocking for 5_000ms under walk_timeout: 1_200 is hard-cut
      #    by SystemsClock.run_bounded at exact total elapsed 1_200ms (150ms sleep + 1_050ms cap).
      :atomics.put(ls_attempts, 1, 0)

      stalled_retry_adapter = fn req ->
        case req.url.path do
          @base ->
            {req,
             Req.Response.json(%{
               "enabled" => true,
               "devices" => [],
               "writes" => %{"enabled" => false, "attached" => false, "device" => ""}
             })}

          @base <> "/ls" ->
            case :atomics.add_get(ls_attempts, 1, 1) do
              1 ->
                {req, %Req.Response{status: 500, body: "database unavailable"}}

              2 ->
                SystemsClock.sleep(5_000)

                {req,
                 Req.Response.json(%{"entries" => [entry("late.txt", "file", 1)], "cursor" => ""})}
            end
        end
      end

      stalled_drive = %{@drive | req_options: [adapter: stalled_retry_adapter]}
      stalled_opts = Files.new_walk_opts(stalled_drive, walk_timeout: 1_200)

      t0 = SystemsClock.monotonic_time(:millisecond)
      assert {:error, {:retryable, :walk_timeout}} = Files.list(stalled_drive, "", stalled_opts)
      assert :atomics.get(ls_attempts, 1) == 2
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 1_200

      # 5) First attempt taking 200ms under walk_timeout: 1_200 leaves 1_000ms (<= 1_000ms threshold),
      #    so no sleep and no 2nd attempt are issued.
      :atomics.put(ls_attempts, 1, 0)

      border_adapter = fn req ->
        case req.url.path do
          @base ->
            {req,
             Req.Response.json(%{
               "enabled" => true,
               "devices" => [],
               "writes" => %{"enabled" => false, "attached" => false, "device" => ""}
             })}

          @base <> "/ls" ->
            :atomics.add(ls_attempts, 1, 1)
            SystemsClock.sleep(200)
            {req, %Req.Response{status: 500, body: "database unavailable"}}
        end
      end

      border_drive = %{@drive | req_options: [adapter: border_adapter]}
      border_opts = Files.new_walk_opts(border_drive, walk_timeout: 1_200)

      t0 = SystemsClock.monotonic_time(:millisecond)
      assert {:error, {:retryable, {:status, 500}}} = Files.list(border_drive, "", border_opts)
      assert :atomics.get(ls_attempts, 1) == 1
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 200
    end

    test "open_newest_with_etag preserves fallback errors in all four dual-read combinations" do
      for {first_status, second_status, expected} <- [
            {404, 503, {:error, {:retryable, {:status, 503}}}},
            {404, 413, {:error, :too_large}},
            {503, 404, {:error, {:retryable, {:status, 503}}}},
            {404, 404, {:error, :not_found}}
          ] do
        test_pid = SystemsRuntime.Proc.self()

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]

          case {conn.request_path, origin} do
            {@base, _} ->
              two_holders(conn)

            {@base <> "/stat", @cloud_origin} ->
              versions_at(conn, @newer)

            {@base <> "/stat", @device_origin} ->
              versions_at(conn, @older)

            {@base <> "/file", @cloud_origin} ->
              SystemsRuntime.Proc.send(test_pid, {:file_fetch, @cloud_origin})
              send_resp(conn, first_status, "first-#{first_status}")

            {@base <> "/file", @device_origin} ->
              SystemsRuntime.Proc.send(test_pid, {:file_fetch, @device_origin})
              send_resp(conn, second_status, "second-#{second_status}")
          end
        end)

        assert Files.read(@drive, "a.md", 1024) == expected
        assert_received {:file_fetch, @cloud_origin}
        assert_received {:file_fetch, @device_origin}
      end
    end

    test "post-response deadline expiry fails single-view ls/stat and dual-view second-leg 404/503 with :walk_timeout" do
      # Single-view (total requests = 1): advancing clock inside the only browse/ls or browse/stat
      # returning 200 must still yield :walk_timeout.
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case conn.request_path do
          @base ->
            browse_status(conn, [device("cloud-1", ["comma-drive"])])

          @base <> "/ls" ->
            SystemsClock.advance(60)
            Req.Test.json(conn, %{"entries" => [entry("a.txt", "file", 1)], "cursor" => ""})

          @base <> "/stat" ->
            SystemsClock.advance(60)
            versions_at(conn, @newer)
        end
      end)

      single_ls_opts = Files.new_walk_opts(@drive, walk_timeout: 50)
      assert {:error, {:retryable, :walk_timeout}} = Files.list(@drive, "", single_ls_opts)

      single_stat_opts = Files.new_walk_opts(@drive, walk_timeout: 50)

      assert {:error, {:retryable, :walk_timeout}} =
               Files.effective_stat(@drive, "a.txt", single_stat_opts)

      # Dual-view: first leg (@device_origin) returns 200, second leg (@cloud_origin) expires
      # and returns 404 or 503 -> must return :walk_timeout, never masked by first leg's 200.
      for second_status <- [404, 503] do
        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]

          case {conn.request_path, origin} do
            {@base, _} ->
              two_holders(conn)

            {@base <> "/ls", @device_origin} ->
              Req.Test.json(conn, %{"entries" => [entry("a.txt", "file", 1)], "cursor" => ""})

            {@base <> "/ls", @cloud_origin} ->
              SystemsClock.advance(60)
              send_resp(conn, second_status, "late-#{second_status}")
          end
        end)

        dual_opts = Files.new_walk_opts(@drive, walk_timeout: 50)
        assert {:error, {:retryable, :walk_timeout}} = Files.list(@drive, "", dual_opts)
      end

      # effective_stat respects a tripped walk_state slot when the surviving view returns 404.
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        origin = query(conn)["origin"]

        case {conn.request_path, origin} do
          {@base, _} -> two_holders(conn)
          {@base <> "/stat", @cloud_origin} -> send_resp(conn, 404, "not_found")
          {@base <> "/stat", @device_origin} -> flunk("tripped local leg must not be queried")
        end
      end)

      tripped_opts = Files.new_walk_opts(@drive, walk_timeout: 5_000)
      :atomics.put(tripped_opts[:walk_state], 1, 1)

      assert {:error, {:retryable, :timeout}} =
               Files.effective_stat(@drive, "missing.txt", tripped_opts)
    end

    test "check_movable inspects all online device holders and rejects when a third device holds a live version" do
      dev_a = "dev-a@default.comma-x.sync.test"
      dev_b = "dev-b@default.comma-x.sync.test"
      checked = :atomics.new(1, [])

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        origin = query(conn)["origin"]

        case {conn.method, conn.request_path, origin} do
          {"GET", @base, _} ->
            browse_status(conn, [
              device("cloud-1", ["comma-drive"]),
              device("dev-a", ["comma-drive"]),
              device("dev-b", ["comma-drive"])
            ])

          {"GET", @base <> "/stat", ^dev_a} ->
            :atomics.add(checked, 1, 1)

            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "r-cloud",
                  "kind" => "file",
                  "mtime_ns" => @newer,
                  "attestors" => [@cloud_origin]
                }
              ]
            })

          {"GET", @base <> "/stat", ^dev_b} ->
            :atomics.add(checked, 1, 1)

            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "r-dev-b",
                  "kind" => "file",
                  "mtime_ns" => @older,
                  "attestors" => [dev_b]
                }
              ]
            })

          {"GET", @base <> "/stat", @cloud_origin} ->
            :atomics.add(checked, 1, 1)

            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "r-cloud",
                  "kind" => "file",
                  "mtime_ns" => @newer,
                  "attestors" => [@cloud_origin]
                }
              ]
            })

          {method, _, _} when method in ["PUT", "DELETE"] ->
            flunk("check_movable must not issue #{method}")
        end
      end)

      assert {:error, :device_published} = Files.check_movable(@drive, "shared.md")
      assert :atomics.get(checked, 1) == 3
    end

    test "check_movable rejects duplicate writes.device labels with distinct origins without PUT or DELETE" do
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case {conn.method, conn.request_path} do
          {"GET", @base} ->
            browse_status(conn, [
              %{
                "device" => "cloud-1",
                "origin" => @cloud_origin,
                "spaces" => ["comma-drive"]
              },
              %{
                "device" => "cloud-1",
                "origin" => "desk-dup@default.comma-x.sync.test",
                "spaces" => ["comma-drive"]
              }
            ])

          {method, _} when method in ["PUT", "DELETE"] ->
            flunk("check_movable must not issue #{method}")

          _ ->
            flunk("duplicate writer label must fail closed during discovery")
        end
      end)

      assert {:error, :device_published} = Files.check_movable(@drive, "dup.md")
    end

    test "3-holder stale hosted deletion by second online device is suppressed consistently across list, stat, read, and stream in both device orders" do
      dev_a = "dev-a@default.comma-x.sync.test"
      dev_b = "dev-b@default.comma-x.sync.test"

      for devices <- [
            [
              device("dev-a", ["comma-drive"]),
              device("dev-b", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ],
            [
              device("dev-b", ["comma-drive"]),
              device("dev-a", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ]
          ] do
        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]
          path = query(conn)["path"]

          case {conn.request_path, path, origin} do
            {@base, _, _} ->
              browse_status(conn, devices)

            {@base <> "/ls", "", ^dev_a} ->
              Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

            {@base <> "/ls", "", ^dev_b} ->
              Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

            {@base <> "/ls", "", @cloud_origin} ->
              stale_b =
                entry("b-deleted.txt", "file", 5)
                |> Map.put("mtime_ns", @newer)
                |> Map.put("origin", dev_b)

              cloud_new =
                entry("cloud-new.txt", "file", 11)
                |> Map.put("mtime_ns", @newer)
                |> Map.put("origin", @cloud_origin)

              Req.Test.json(conn, %{"entries" => [stale_b, cloud_new], "cursor" => ""})

            {@base <> "/stat", "b-deleted.txt", ^dev_a} ->
              send_resp(conn, 404, "not_found")

            {@base <> "/stat", "b-deleted.txt", ^dev_b} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "tomb-b",
                    "kind" => "tombstone",
                    "mtime_ns" => 0,
                    "attestors" => [dev_b]
                  }
                ]
              })

            {@base <> "/stat", "b-deleted.txt", @cloud_origin} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "stale-b-root",
                    "kind" => "file",
                    "size" => 5,
                    "mtime_ns" => @newer,
                    "attestors" => [dev_b]
                  }
                ]
              })

            {@base <> "/stat", "cloud-new.txt", ^dev_a} ->
              send_resp(conn, 404, "not_found")

            {@base <> "/stat", "cloud-new.txt", ^dev_b} ->
              send_resp(conn, 404, "not_found")

            {@base <> "/stat", "cloud-new.txt", @cloud_origin} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "cloud-root",
                    "kind" => "file",
                    "size" => 11,
                    "mtime_ns" => @newer,
                    "attestors" => [@cloud_origin]
                  }
                ]
              })

            {@base <> "/file", "cloud-new.txt", @cloud_origin} ->
              send_resp(conn, 200, "cloud-fresh")

            {@base <> "/file", "b-deleted.txt", _} ->
              flunk("should not download deleted file b-deleted.txt")
          end
        end)

        assert {:ok, [%{path: "cloud-new.txt", origin: @cloud_origin}]} = Files.list(@drive, "")
        assert {:ok, :deleted} = Files.effective_stat(@drive, "b-deleted.txt")

        assert {:ok, %{root: "cloud-root", size: 11}} =
                 Files.effective_stat(@drive, "cloud-new.txt")

        assert {:error, :not_found} = Files.read(@drive, "b-deleted.txt", 1024)
        assert {:error, :not_found} = Files.stream(@drive, "b-deleted.txt")
        assert {:ok, "cloud-fresh", false} = Files.read(@drive, "cloud-new.txt", 1024)
      end
    end

    test "3-holder steady-state, LAN P2P single-side, and subdir deletions vanish across all entry points in both device orders with zero file fetches" do
      dev_a = "dev-a@default.comma-x.sync.test"
      dev_b = "dev-b@default.comma-x.sync.test"

      for devices <- [
            [
              device("dev-a", ["comma-drive"]),
              device("dev-b", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ],
            [
              device("dev-b", ["comma-drive"]),
              device("dev-a", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ]
          ] do
        file_fetches = :atomics.new(1, [])

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]
          path = query(conn)["path"]

          b_steady_entry =
            entry("b-steady.txt", "file", 6)
            |> Map.put("mtime_ns", @newer)
            |> Map.put("origin", dev_b)

          b_lan_entry =
            entry("b-lan.txt", "file", 5)
            |> Map.put("mtime_ns", @newer)
            |> Map.put("origin", dev_b)

          b_sub_entry =
            entry("sub/b-sub.txt", "file", 7)
            |> Map.put("name", "b-sub.txt")
            |> Map.put("mtime_ns", @newer)
            |> Map.put("origin", dev_b)

          case {conn.request_path, path, origin} do
            {@base, _, _} ->
              browse_status(conn, devices)

            {@base <> "/ls", "", ^dev_a} ->
              Req.Test.json(conn, %{"entries" => [b_steady_entry, b_lan_entry], "cursor" => ""})

            {@base <> "/ls", "", @cloud_origin} ->
              Req.Test.json(conn, %{"entries" => [b_steady_entry], "cursor" => ""})

            {@base <> "/ls", "", ^dev_b} ->
              Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

            {@base <> "/ls", "sub", ^dev_a} ->
              send_resp(conn, 404, "not_found")

            {@base <> "/ls", "sub", @cloud_origin} ->
              Req.Test.json(conn, %{"entries" => [b_sub_entry], "cursor" => ""})

            {@base <> "/ls", "sub", ^dev_b} ->
              send_resp(conn, 404, "not_found")

            {@base <> "/stat", "b-steady.txt", o} when o in [dev_a, @cloud_origin] ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "steady-b-root",
                    "kind" => "file",
                    "size" => 6,
                    "mtime_ns" => @newer,
                    "attestors" => [dev_b]
                  }
                ]
              })

            {@base <> "/stat", "b-lan.txt", ^dev_a} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "lan-b-root",
                    "kind" => "file",
                    "size" => 5,
                    "mtime_ns" => @newer,
                    "attestors" => [dev_b]
                  }
                ]
              })

            {@base <> "/stat", "b-lan.txt", @cloud_origin} ->
              send_resp(conn, 404, "not_found")

            {@base <> "/stat", "sub/b-sub.txt", ^dev_a} ->
              send_resp(conn, 404, "not_found")

            {@base <> "/stat", "sub/b-sub.txt", @cloud_origin} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "sub-b-root",
                    "kind" => "file",
                    "size" => 7,
                    "mtime_ns" => @newer,
                    "attestors" => [dev_b]
                  }
                ]
              })

            {@base <> "/stat", p, ^dev_b}
            when p in ["b-steady.txt", "b-lan.txt", "sub/b-sub.txt"] ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "tomb-b",
                    "kind" => "tombstone",
                    "mtime_ns" => 0,
                    "attestors" => [dev_b]
                  }
                ]
              })

            {@base <> "/file", _, _} ->
              :atomics.add(file_fetches, 1, 1)
              flunk("must not fetch /browse/file for retracted third-device paths")
          end
        end)

        assert {:ok, []} = Files.list(@drive, "")
        assert {:ok, []} = Files.list(@drive, "sub")
        assert {:ok, false} = Files.dir_exists?(@drive, "sub")

        for gone <- ["b-steady.txt", "b-lan.txt", "sub/b-sub.txt"] do
          assert {:ok, :deleted} = Files.effective_stat(@drive, gone)
          assert {:error, :not_found} = Files.read(@drive, gone, 1024)
          assert {:error, :not_found} = Files.stream(@drive, gone)
        end

        assert :atomics.get(file_fetches, 1) == 0
      end
    end

    test "3-holder symmetric merge falls back to surviving forked version (including mixed branches and non-zero tombstone mtime) and preserves co-signed versions across list, dir_exists?, stat, and read in both device orders" do
      dev_a = "dev-a@default.comma-x.sync.test"
      dev_b = "dev-b@default.comma-x.sync.test"

      for devices <- [
            [
              device("dev-a", ["comma-drive"]),
              device("dev-b", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ],
            [
              device("dev-b", ["comma-drive"]),
              device("dev-a", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ]
          ],
          tomb_mtime <- [0, @older, 9_000],
          dev_b_mixed? <- [false, true] do
        cloud_forked_fetches = :atomics.new(1, [])

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          params = query(conn)
          origin = params["origin"]
          path = params["path"]
          all? = params["all"] == "1"

          forked_a_entry =
            entry("forked.txt", "file", 10)
            |> Map.put("root", "a-root")
            |> Map.put("mtime_ns", @older)
            |> Map.put("origin", dev_a)

          forked_b_entry =
            entry("forked.txt", "file", 10)
            |> Map.put("root", "b-root")
            |> Map.put("mtime_ns", @newer)
            |> Map.put("origin", dev_b)

          co_all = [
            %{
              "root" => "co-root",
              "kind" => "file",
              "size" => 14,
              "mtime_ns" => @older,
              "attestors" => [dev_a, dev_b]
            }
          ]

          co_tomb = %{
            "root" => "tomb-b",
            "kind" => "tombstone",
            "mtime_ns" => tomb_mtime,
            "attestors" => [dev_b]
          }

          cosigned_entry = fn entry_path ->
            base =
              entry(entry_path, "file", 14)
              |> Map.put("name", Path.basename(entry_path))
              |> Map.put("root", "co-root")
              |> Map.put("mtime_ns", @older)
              |> Map.put("origin", dev_b)

            if all?, do: Map.put(base, "all", co_all), else: base
          end

          cosigned_dev_b_mixed = fn entry_path ->
            base =
              entry(entry_path, "file", 14)
              |> Map.put("name", Path.basename(entry_path))
              |> Map.put("root", "co-root")
              |> Map.put("mtime_ns", @older)
              |> Map.put("origin", dev_a)

            if all?, do: Map.put(base, "all", co_all ++ [co_tomb]), else: base
          end

          case {conn.request_path, path, origin} do
            {@base, _, _} ->
              browse_status(conn, devices)

            {@base <> "/ls", "", ^dev_a} ->
              assert all?

              Req.Test.json(conn, %{
                "entries" => [cosigned_entry.("cosigned.txt"), forked_a_entry],
                "cursor" => ""
              })

            {@base <> "/ls", "", @cloud_origin} ->
              assert all?

              Req.Test.json(conn, %{
                "entries" => [cosigned_entry.("cosigned.txt"), forked_b_entry],
                "cursor" => ""
              })

            {@base <> "/ls", "", ^dev_b} ->
              assert all?

              entries =
                if dev_b_mixed?,
                  do: [cosigned_dev_b_mixed.("cosigned.txt"), forked_a_entry],
                  else: []

              Req.Test.json(conn, %{"entries" => entries, "cursor" => ""})

            {@base <> "/ls", "co_sub", o} when o in [dev_a, @cloud_origin] ->
              assert all?

              Req.Test.json(conn, %{
                "entries" => [cosigned_entry.("co_sub/cosigned.txt")],
                "cursor" => ""
              })

            {@base <> "/ls", "co_sub", ^dev_b} ->
              assert all?
              send_resp(conn, 404, "not_found")

            {@base <> "/stat", "forked.txt", ^dev_a} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "a-root",
                    "kind" => "file",
                    "size" => 10,
                    "mtime_ns" => @older,
                    "attestors" => [dev_a]
                  }
                ]
              })

            {@base <> "/stat", "forked.txt", @cloud_origin} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "b-root",
                    "kind" => "file",
                    "size" => 10,
                    "mtime_ns" => @newer,
                    "attestors" => [dev_b]
                  }
                ]
              })

            {@base <> "/stat", "forked.txt", ^dev_b} ->
              versions =
                if dev_b_mixed? do
                  [
                    %{
                      "root" => "a-root",
                      "kind" => "file",
                      "size" => 10,
                      "mtime_ns" => @older,
                      "attestors" => [dev_a]
                    },
                    co_tomb
                  ]
                else
                  [co_tomb]
                end

              Req.Test.json(conn, %{"versions" => versions})

            {@base <> "/file", "forked.txt", o} when o in [dev_a, dev_b] ->
              conn
              |> put_resp_header("x-synch-root", "a-root")
              |> send_resp(200, "from-dev-a")

            {@base <> "/file", "forked.txt", @cloud_origin} ->
              :atomics.add(cloud_forked_fetches, 1, 1)
              flunk("must not fetch retracted b-root bytes from cloud-1")

            {@base <> "/stat", "cosigned.txt", o} when o in [dev_a, @cloud_origin] ->
              Req.Test.json(conn, %{"versions" => co_all})

            {@base <> "/stat", "cosigned.txt", ^dev_b} ->
              Req.Test.json(conn, %{"versions" => [co_tomb]})

            {@base <> "/file", "cosigned.txt", @cloud_origin} ->
              send_resp(conn, 200, "cosigned-bytes")
          end
        end)

        assert {:ok,
                [
                  %{path: "cosigned.txt", root: "co-root", origin: ^dev_a} = co_out,
                  %{path: "forked.txt", root: "a-root", origin: ^dev_a} = forked_out
                ]} = Files.list(@drive, "")

        refute Map.has_key?(co_out, :all)
        refute Map.has_key?(forked_out, :all)

        assert {:ok, [%{path: "co_sub/cosigned.txt", root: "co-root", origin: ^dev_a}]} =
                 Files.list(@drive, "co_sub")

        assert {:ok, true} = Files.dir_exists?(@drive, "co_sub")

        assert {:ok, %{root: "a-root", mtime_ns: @older}} =
                 Files.effective_stat(@drive, "forked.txt")

        assert {:ok, "from-dev-a", false} = Files.read(@drive, "forked.txt", 1024)

        assert {:ok, "from-dev-a", false, "a-root"} =
                 Files.read_with_etag(@drive, "forked.txt", 1024)

        assert {:ok, stream, _size} = Files.stream(@drive, "forked.txt")
        assert IO.iodata_to_binary(Enum.to_list(stream)) == "from-dev-a"
        assert :atomics.get(cloud_forked_fetches, 1) == 0

        assert {:ok, %{root: "co-root"}} = Files.effective_stat(@drive, "cosigned.txt")
        assert {:ok, "cosigned-bytes", false} = Files.read(@drive, "cosigned.txt", 1024)
      end
    end

    test "dir_exists? and list suppress dual distinct-origin retracted copies on the same path" do
      dev_a = "dev-a@default.comma-x.sync.test"
      dev_b = "dev-b@default.comma-x.sync.test"
      dev_c = "dev-c@default.comma-x.sync.test"

      devices = [
        device("dev-a", ["comma-drive"]),
        device("dev-b", ["comma-drive"]),
        device("dev-c", ["comma-drive"]),
        device("cloud-1", ["comma-drive"])
      ]

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        origin = query(conn)["origin"]
        path = query(conn)["path"]

        case {conn.request_path, path, origin} do
          {@base, _, _} ->
            browse_status(conn, devices)

          {@base <> "/ls", "sub", ^dev_a} ->
            stale_c =
              entry("sub/x", "file", 5)
              |> Map.put("name", "x")
              |> Map.put("mtime_ns", @older)
              |> Map.put("origin", dev_c)

            Req.Test.json(conn, %{"entries" => [stale_c], "cursor" => ""})

          {@base <> "/ls", "sub", @cloud_origin} ->
            stale_b =
              entry("sub/x", "file", 5)
              |> Map.put("name", "x")
              |> Map.put("mtime_ns", @newer)
              |> Map.put("origin", dev_b)

            Req.Test.json(conn, %{"entries" => [stale_b], "cursor" => ""})

          {@base <> "/ls", "sub", ^dev_b} ->
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

          {@base <> "/ls", "sub", ^dev_c} ->
            send_resp(conn, 404, "not_found")
        end
      end)

      assert {:ok, []} = Files.list(@drive, "sub")
      assert {:ok, false} = Files.dir_exists?(@drive, "sub")
    end

    test "truncated author listing drops retracted entries within scanned range while preserving unscanned entries beyond max_path" do
      dev_a = "dev-a@default.comma-x.sync.test"
      dev_b = "dev-b@default.comma-x.sync.test"

      devices = [
        device("dev-a", ["comma-drive"]),
        device("dev-b", ["comma-drive"]),
        device("cloud-1", ["comma-drive"])
      ]

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        origin = query(conn)["origin"]
        cursor = query(conn)["cursor"]

        a_gone =
          entry("a-gone.txt", "file", 4)
          |> Map.put("mtime_ns", @older)
          |> Map.put("origin", dev_b)

        m_mid =
          entry("m-mid.txt", "file", 5)
          |> Map.put("mtime_ns", @older)
          |> Map.put("origin", dev_b)

        z_beyond =
          entry("z-beyond.txt", "file", 6)
          |> Map.put("mtime_ns", @newer)
          |> Map.put("origin", dev_b)

        case {conn.request_path, origin, cursor} do
          {@base, _, _} ->
            browse_status(conn, devices)

          {@base <> "/ls", ^dev_a, _} ->
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

          {@base <> "/ls", @cloud_origin, _} ->
            Req.Test.json(conn, %{"entries" => [a_gone, z_beyond], "cursor" => ""})

          {@base <> "/ls", ^dev_b, nil} ->
            Req.Test.json(conn, %{"entries" => [m_mid], "cursor" => "stuck"})

          {@base <> "/ls", ^dev_b, "stuck"} ->
            Req.Test.json(conn, %{"entries" => [], "cursor" => "stuck"})
        end
      end)

      assert {:ok, entries} = Files.list(@drive, "")
      assert Enum.map(entries, & &1.path) == ["m-mid.txt", "z-beyond.txt"]
    end

    test "online device holder budget succeeds at 8 devices and fails closed at 9 with 1 /browse request and 0 /ls /stat /file" do
      eight_devices =
        for(i <- 1..8, do: device("dev-#{i}", ["comma-drive"])) ++
          [device("cloud-1", ["comma-drive"])]

      dev8_origin = "dev-8@default.comma-x.sync.test"

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        origin = query(conn)["origin"]
        path = query(conn)["path"]

        case {conn.request_path, path, origin} do
          {@base, _, _} ->
            browse_status(conn, eight_devices)

          {@base <> "/ls", "", @cloud_origin} ->
            stale =
              entry("gone.txt", "file", 4)
              |> Map.put("mtime_ns", @newer)
              |> Map.put("origin", dev8_origin)

            Req.Test.json(conn, %{"entries" => [stale], "cursor" => ""})

          {@base <> "/ls", "", _dev_origin} ->
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

          {@base <> "/stat", "gone.txt", @cloud_origin} ->
            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "r8",
                  "kind" => "file",
                  "size" => 4,
                  "mtime_ns" => @newer,
                  "attestors" => [dev8_origin]
                }
              ]
            })

          {@base <> "/stat", "gone.txt", _dev_origin} ->
            send_resp(conn, 404, "not_found")

          {@base <> "/file", _, _} ->
            flunk("must not fetch retracted file at 8-device budget")
        end
      end)

      assert {:ok, %{browse_enabled: true, attached: true, writes: true}} = Files.status(@drive)
      assert {:ok, []} = Files.list(@drive, "")
      assert {:ok, false} = Files.dir_exists?(@drive, "")
      assert {:ok, :deleted} = Files.effective_stat(@drive, "gone.txt")
      assert {:error, :not_found} = Files.read(@drive, "gone.txt", 1024)

      nine_devices =
        for(i <- 1..9, do: device("dev-#{i}", ["comma-drive"])) ++
          [device("cloud-1", ["comma-drive"])]

      for {label, call} <- [
            {"status", fn -> Files.status(@drive) end},
            {"list", fn -> Files.list(@drive, "") end},
            {"dir_exists?", fn -> Files.dir_exists?(@drive, "") end},
            {"effective_stat", fn -> Files.effective_stat(@drive, "gone.txt") end},
            {"read", fn -> Files.read(@drive, "gone.txt", 1024) end},
            {"stream", fn -> Files.stream(@drive, "gone.txt") end}
          ] do
        reqs = :atomics.new(1, [])

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          :atomics.add(reqs, 1, 1)

          case conn.request_path do
            @base ->
              browse_status(conn, nine_devices)

            other ->
              flunk("#{label}: expected 0 follow-up requests at 9 devices, got #{other}")
          end
        end)

        assert {:error, {:retryable, :probe_budget_exceeded}} = call.()
        assert :atomics.get(reqs, 1) == 1
      end

      assert SalixAgent.DriveMount.describe({:retryable, :probe_budget_exceeded}) =~
               "too many online devices"

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        assert conn.request_path == @base

        Req.Test.json(conn, %{
          "enabled" => false,
          "devices" => nine_devices,
          "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
        })
      end)

      assert {:ok, %{browse_enabled: false, attached: true, writes: true}} = Files.status(@drive)
    end

    test "list and dir_exists? surface upstream failure instead of empty/false when surviving leg returns 200 entries=[] and another leg fails or is tripped" do
      dev_a = "dev-a@default.comma-x.sync.test"
      dev_b = "dev-b@default.comma-x.sync.test"

      # 1) Root "" with one side 200 entries=[] and the other 503 or timeout (both device orders).
      for devices <- [
            [device("dev-a", ["comma-drive"]), device("dev-b", ["comma-drive"])],
            [device("dev-b", ["comma-drive"]), device("dev-a", ["comma-drive"])]
          ],
          failure_mode <- [:status_503, :timeout] do
        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]

          case {conn.request_path, origin} do
            {@base, _} ->
              Req.Test.json(conn, %{"enabled" => true, "devices" => devices})

            {@base <> "/ls", ^dev_a} ->
              Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

            {@base <> "/ls", ^dev_b} ->
              case failure_mode do
                :status_503 -> send_resp(conn, 503, "upstream down")
                :timeout -> Req.Test.transport_error(conn, :timeout)
              end
          end
        end)

        case failure_mode do
          :status_503 ->
            assert {:error, {:retryable, {:status, 503}}} = Files.list(@drive, "")
            assert {:error, {:retryable, {:status, 503}}} = Files.dir_exists?(@drive, "")

          :timeout ->
            assert {:error, {:retryable, _}} = Files.list(@drive, "")
            assert {:error, {:retryable, _}} = Files.dir_exists?(@drive, "")
        end
      end

      # 2) Shared walk_opts: root "" and "has_live" degrade with live entries, while
      #    sibling "empty_survivor" (200 entries=[] + tripped failing leg) surfaces 503
      #    and never hits the failing leg more than once.
      for devices <- [
            [device("dev-a", ["comma-drive"]), device("dev-b", ["comma-drive"])],
            [device("dev-b", ["comma-drive"]), device("dev-a", ["comma-drive"])]
          ] do
        dev_b_hits = :atomics.new(1, [])

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]
          path = query(conn)["path"]

          case {conn.request_path, path, origin} do
            {@base, _, _} ->
              Req.Test.json(conn, %{"enabled" => true, "devices" => devices})

            {@base <> "/ls", _, ^dev_b} ->
              :atomics.add(dev_b_hits, 1, 1)
              send_resp(conn, 503, "upstream down")

            {@base <> "/ls", "", ^dev_a} ->
              Req.Test.json(conn, %{
                "entries" => [
                  entry("has_live", "dir", 0) |> Map.put("origin", dev_a),
                  entry("empty_survivor", "dir", 0) |> Map.put("origin", dev_a)
                ],
                "cursor" => ""
              })

            {@base <> "/ls", "has_live", ^dev_a} ->
              Req.Test.json(conn, %{
                "entries" => [
                  entry("has_live/a.txt", "file", 3)
                  |> Map.put("name", "a.txt")
                  |> Map.put("origin", dev_a)
                ],
                "cursor" => ""
              })

            {@base <> "/ls", "empty_survivor", ^dev_a} ->
              Req.Test.json(conn, %{"entries" => [], "cursor" => ""})
          end
        end)

        walk_opts = Files.new_walk_opts(@drive)

        assert {:ok, [%{path: "empty_survivor"}, %{path: "has_live"}]} =
                 Files.list(@drive, "", walk_opts)

        assert {:ok, [%{path: "has_live/a.txt"}]} = Files.list(@drive, "has_live", walk_opts)

        assert {:error, {:retryable, {:status, 503}}} =
                 Files.list(@drive, "empty_survivor", walk_opts)

        assert {:error, {:retryable, {:status, 503}}} =
                 Files.dir_exists?(@drive, "empty_survivor", walk_opts)

        assert :atomics.get(dev_b_hits, 1) == 2
      end
    end

    test "walk_state trips failing 3rd online device after first 503 or timeout across sibling dirs" do
      dev_a = "dev-a@default.comma-x.sync.test"
      dev_b = "dev-b@default.comma-x.sync.test"

      devices = [
        device("dev-a", ["comma-drive"]),
        device("dev-b", ["comma-drive"]),
        device("cloud-1", ["comma-drive"])
      ]

      for failure_mode <- [:status_503, :timeout] do
        dev_b_hits = :atomics.new(1, [])

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]
          path = query(conn)["path"]

          case {conn.request_path, origin} do
            {@base, _} ->
              browse_status(conn, devices)

            {@base <> "/ls", ^dev_b} ->
              :atomics.add(dev_b_hits, 1, 1)

              case failure_mode do
                :status_503 -> send_resp(conn, 503, "upstream down")
                :timeout -> Req.Test.transport_error(conn, :timeout)
              end

            {@base <> "/ls", ^dev_a} ->
              item =
                entry(if(path == "", do: "a.txt", else: "#{path}/a.txt"), "file", 3)
                |> Map.put("origin", dev_a)

              Req.Test.json(conn, %{"entries" => [item], "cursor" => ""})

            {@base <> "/ls", @cloud_origin} ->
              item =
                entry(if(path == "", do: "c.txt", else: "#{path}/c.txt"), "file", 3)
                |> Map.put("origin", @cloud_origin)

              Req.Test.json(conn, %{"entries" => [item], "cursor" => ""})
          end
        end)

        walk_opts = Files.new_walk_opts(@drive)

        for dir <- ["", "dir1", "dir2", "dir3"] do
          assert {:ok, entries} = Files.list(@drive, dir, walk_opts)
          expected = if dir == "", do: ["a.txt", "c.txt"], else: ["#{dir}/a.txt", "#{dir}/c.txt"]
          assert Enum.map(entries, & &1.path) == expected
        end

        assert :atomics.get(dev_b_hits, 1) == 2
      end
    end

    test "cloud-1 shadowing a-root behind retracted b-root is never downloaded, and /file response root mismatch falls back or fails closed" do
      dev_a = "dev-a@default.comma-x.sync.test"
      dev_b = "dev-b@default.comma-x.sync.test"

      for devices <- [
            [
              device("dev-a", ["comma-drive"]),
              device("dev-b", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ],
            [
              device("dev-b", ["comma-drive"]),
              device("dev-a", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ]
          ],
          dev_b_has_a? <- [false, true] do
        cloud_file_fetches = :atomics.new(1, [])

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]
          path = query(conn)["path"]

          a_entry =
            entry("shadow.txt", "file", 6)
            |> Map.put("root", "a-root")
            |> Map.put("mtime_ns", @older)
            |> Map.put("origin", dev_a)

          b_entry =
            entry("shadow.txt", "file", 6)
            |> Map.put("root", "b-root")
            |> Map.put("mtime_ns", @newer)
            |> Map.put("origin", dev_b)

          case {conn.request_path, path, origin} do
            {@base, _, _} ->
              browse_status(conn, devices)

            {@base <> "/ls", "", ^dev_a} ->
              Req.Test.json(conn, %{"entries" => [a_entry], "cursor" => ""})

            {@base <> "/ls", "", ^dev_b} ->
              Req.Test.json(conn, %{
                "entries" => if(dev_b_has_a?, do: [a_entry], else: []),
                "cursor" => ""
              })

            {@base <> "/ls", "", @cloud_origin} ->
              Req.Test.json(conn, %{"entries" => [b_entry], "cursor" => ""})

            {@base <> "/stat", "shadow.txt", ^dev_a} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "a-root",
                    "kind" => "file",
                    "size" => 6,
                    "mtime_ns" => @older,
                    "attestors" => [dev_a]
                  }
                ]
              })

            {@base <> "/stat", "shadow.txt", ^dev_b} ->
              vs =
                if dev_b_has_a? do
                  [
                    %{
                      "root" => "a-root",
                      "kind" => "file",
                      "size" => 6,
                      "mtime_ns" => @older,
                      "attestors" => [dev_a]
                    },
                    %{
                      "root" => "tomb-b",
                      "kind" => "tombstone",
                      "mtime_ns" => 0,
                      "attestors" => [dev_b]
                    }
                  ]
                else
                  [
                    %{
                      "root" => "tomb-b",
                      "kind" => "tombstone",
                      "mtime_ns" => 0,
                      "attestors" => [dev_b]
                    }
                  ]
                end

              Req.Test.json(conn, %{"versions" => vs})

            {@base <> "/stat", "shadow.txt", @cloud_origin} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "a-root",
                    "kind" => "file",
                    "size" => 6,
                    "mtime_ns" => @older,
                    "attestors" => [dev_a]
                  },
                  %{
                    "root" => "b-root",
                    "kind" => "file",
                    "size" => 6,
                    "mtime_ns" => @newer,
                    "attestors" => [dev_b]
                  }
                ]
              })

            {@base <> "/file", "shadow.txt", o} when o in [dev_a, dev_b] ->
              conn
              |> put_resp_header("x-synch-root", "a-root")
              |> send_resp(200, "from-a")

            {@base <> "/file", "shadow.txt", @cloud_origin} ->
              :atomics.add(cloud_file_fetches, 1, 1)

              flunk(
                "must not fetch /browse/file from cloud-1 when its selected version is retracted b-root"
              )
          end
        end)

        assert {:ok, [%{path: "shadow.txt", root: "a-root", origin: ^dev_a}]} =
                 Files.list(@drive, "")

        assert {:ok, %{root: "a-root", mtime_ns: @older}} =
                 Files.effective_stat(@drive, "shadow.txt")

        assert {:ok, "from-a", false} = Files.read(@drive, "shadow.txt", 1024)
        assert {:ok, "from-a", false, "a-root"} = Files.read_with_etag(@drive, "shadow.txt", 1024)
        assert {:ok, stream, _size} = Files.stream(@drive, "shadow.txt")
        assert IO.iodata_to_binary(Enum.to_list(stream)) == "from-a"
        assert :atomics.get(cloud_file_fetches, 1) == 0
      end

      # Concurrent /browse/file response root mismatch:
      # 1) Preferred leg races and returns known retracted b-root -> falls back to dev-a's a-root.
      devices = [
        device("dev-a", ["comma-drive"]),
        device("dev-b", ["comma-drive"]),
        device("cloud-1", ["comma-drive"])
      ]

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        origin = query(conn)["origin"]

        case {conn.request_path, origin} do
          {@base, _} ->
            browse_status(conn, devices)

          {@base <> "/stat", o} when o in [dev_a, @cloud_origin] ->
            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "b-root",
                  "kind" => "file",
                  "size" => 6,
                  "mtime_ns" => @older,
                  "attestors" => [dev_b]
                },
                %{
                  "root" => "a-root",
                  "kind" => "file",
                  "size" => 6,
                  "mtime_ns" => @newer,
                  "attestors" => [dev_a]
                }
              ]
            })

          {@base <> "/stat", ^dev_b} ->
            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "tomb-b",
                  "kind" => "tombstone",
                  "mtime_ns" => 0,
                  "attestors" => [dev_b]
                }
              ]
            })

          {@base <> "/file", @cloud_origin} ->
            conn
            |> put_resp_header("x-synch-root", "b-root")
            |> send_resp(200, "stale-b")

          {@base <> "/file", ^dev_a} ->
            conn
            |> put_resp_header("x-synch-root", "a-root")
            |> send_resp(200, "from-a")
        end
      end)

      assert {:ok, "from-a", false, "a-root"} = Files.read_with_etag(@drive, "race.txt", 1024)

      # 2) Sole live leg races with known retracted b-root -> :not_found;
      #    with unknown new c-root -> {:retryable, :version_changed}.
      for {resp_root, expected_err} <- [
            {"b-root", {:error, :not_found}},
            {"c-root", {:error, {:retryable, :version_changed}}}
          ] do
        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]

          case {conn.request_path, origin} do
            {@base, _} ->
              browse_status(conn, devices)

            {@base <> "/stat", ^dev_a} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "b-root",
                    "kind" => "file",
                    "size" => 6,
                    "mtime_ns" => @older,
                    "attestors" => [dev_b]
                  },
                  %{
                    "root" => "a-root",
                    "kind" => "file",
                    "size" => 6,
                    "mtime_ns" => @newer,
                    "attestors" => [dev_a]
                  }
                ]
              })

            {@base <> "/stat", ^dev_b} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "tomb-b",
                    "kind" => "tombstone",
                    "mtime_ns" => 0,
                    "attestors" => [dev_b]
                  }
                ]
              })

            {@base <> "/stat", @cloud_origin} ->
              send_resp(conn, 404, "not_found")

            {@base <> "/file", ^dev_a} ->
              conn
              |> put_resp_header("x-synch-root", resp_root)
              |> send_resp(200, "wrong-bytes")
          end
        end)

        assert ^expected_err = Files.read(@drive, "race.txt", 1024)
      end
    end

    test "browse/stat 404 + 503 preserves 503 consistently across effective_stat, read, read_with_etag, and stream with zero /file fetches" do
      for {dev_status, cloud_status} <- [{404, 503}, {503, 404}] do
        file_fetches = :atomics.new(1, [])

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          hosted? = query(conn)["origin"] == @cloud_origin

          case conn.request_path do
            @base ->
              two_holders(conn)

            @base <> "/stat" ->
              status = if hosted?, do: cloud_status, else: dev_status
              send_resp(conn, status, if(status == 404, do: "not_found", else: "upstream error"))

            @base <> "/file" ->
              :atomics.add(file_fetches, 1, 1)

              flunk(
                "must not fetch /browse/file when /browse/stat has 0 live candidates and an upstream 503"
              )
          end
        end)

        assert {:error, {:retryable, {:status, 503}}} = Files.effective_stat(@drive, "x.md")
        assert {:error, {:retryable, {:status, 503}}} = Files.read(@drive, "x.md", 1024)
        assert {:error, {:retryable, {:status, 503}}} = Files.read_with_etag(@drive, "x.md", 1024)
        assert {:error, {:retryable, {:status, 503}}} = Files.stream(@drive, "x.md")
        assert :atomics.get(file_fetches, 1) == 0
      end
    end

    test "tombstone or retracted candidate plus 503 (or tripped walk_state) surfaces upstream error instead of :deleted/:not_found with zero /file fetches" do
      dev_a = "dev-a@default.comma-x.sync.test"
      dev_b = "dev-b@default.comma-x.sync.test"

      # 1) Zero-mtime tombstone on one device + 503 on the other device (both orders).
      for devices <- [
            [device("dev-a", ["comma-drive"]), device("dev-b", ["comma-drive"])],
            [device("dev-b", ["comma-drive"]), device("dev-a", ["comma-drive"])]
          ] do
        file_fetches = :atomics.new(1, [])

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]

          case {conn.request_path, origin} do
            {@base, _} ->
              Req.Test.json(conn, %{"enabled" => true, "devices" => devices})

            {@base <> "/stat", ^dev_a} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "tomb-a",
                    "kind" => "tombstone",
                    "mtime_ns" => 0,
                    "attestors" => [dev_a]
                  }
                ]
              })

            {@base <> "/stat", ^dev_b} ->
              send_resp(conn, 503, "upstream down")

            {@base <> "/file", _} ->
              :atomics.add(file_fetches, 1, 1)
              flunk("must not fetch /browse/file when tombstone + 503 yields 0 live candidates")
          end
        end)

        assert {:error, {:retryable, {:status, 503}}} = Files.effective_stat(@drive, "t.md")
        assert {:error, {:retryable, {:status, 503}}} = Files.read(@drive, "t.md", 1024)
        assert {:error, {:retryable, {:status, 503}}} = Files.read_with_etag(@drive, "t.md", 1024)
        assert {:error, {:retryable, {:status, 503}}} = Files.stream(@drive, "t.md")
        assert :atomics.get(file_fetches, 1) == 0
      end

      # 2) Retracted candidate (dev-a tombstone + cloud-1 stale dev-a root) + dev-b 503 or tripped walk_state.
      for devices <- [
            [
              device("dev-a", ["comma-drive"]),
              device("dev-b", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ],
            [
              device("dev-b", ["comma-drive"]),
              device("dev-a", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ]
          ] do
        file_fetches = :atomics.new(1, [])
        dev_b_stat_hits = :atomics.new(1, [])

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]

          case {conn.request_path, origin} do
            {@base, _} ->
              browse_status(conn, devices)

            {@base <> "/stat", ^dev_a} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "tomb-a",
                    "kind" => "tombstone",
                    "mtime_ns" => 0,
                    "attestors" => [dev_a]
                  }
                ]
              })

            {@base <> "/stat", @cloud_origin} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "stale-a-root",
                    "kind" => "file",
                    "size" => 5,
                    "mtime_ns" => @newer,
                    "attestors" => [dev_a]
                  }
                ]
              })

            {@base <> "/stat", ^dev_b} ->
              :atomics.add(dev_b_stat_hits, 1, 1)
              send_resp(conn, 503, "upstream down")

            {@base <> "/file", _} ->
              :atomics.add(file_fetches, 1, 1)
              flunk("must not fetch /browse/file when retracted + 503 yields 0 live candidates")
          end
        end)

        assert {:error, {:retryable, {:status, 503}}} = Files.effective_stat(@drive, "r.md")
        assert {:error, {:retryable, {:status, 503}}} = Files.read(@drive, "r.md", 1024)
        assert {:error, {:retryable, {:status, 503}}} = Files.read_with_etag(@drive, "r.md", 1024)
        assert {:error, {:retryable, {:status, 503}}} = Files.stream(@drive, "r.md")

        # When dev-b is already tripped in walk_state, effective_stat surfaces the tripped reason
        # without issuing a second /stat request to dev-b.
        :atomics.put(dev_b_stat_hits, 1, 0)
        walk_opts = Files.new_walk_opts(@drive)

        assert {:error, {:retryable, {:status, 503}}} =
                 Files.effective_stat(@drive, "r.md", walk_opts)

        assert {:error, {:retryable, {:status, 503}}} =
                 Files.effective_stat(@drive, "r.md", walk_opts)

        assert :atomics.get(dev_b_stat_hits, 1) == 2
        assert :atomics.get(file_fetches, 1) == 0
      end
    end

    test "same-author overwrite to a different non-empty root at equal or smaller mtime_ns drops stale cached old-root across list, dir_exists?, effective_stat, and read" do
      dev_a = "dev-a@default.comma-x.sync.test"

      devices = [
        device("dev-a", ["comma-drive"]),
        device("cloud-1", ["comma-drive"])
      ]

      for new_mtime <- [@newer, @older] do
        cloud_file_fetches = :atomics.new(1, [])

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]
          path = query(conn)["path"]

          new_entry =
            entry("doc.txt", "file", 12)
            |> Map.put("root", "new-root")
            |> Map.put("mtime_ns", new_mtime)
            |> Map.put("origin", dev_a)

          old_entry =
            entry("doc.txt", "file", 12)
            |> Map.put("root", "old-root")
            |> Map.put("mtime_ns", @newer)
            |> Map.put("origin", dev_a)

          case {conn.request_path, path, origin} do
            {@base, _, _} ->
              browse_status(conn, devices)

            {@base <> "/ls", "", ^dev_a} ->
              Req.Test.json(conn, %{"entries" => [new_entry], "cursor" => ""})

            {@base <> "/ls", "", @cloud_origin} ->
              Req.Test.json(conn, %{"entries" => [old_entry], "cursor" => ""})

            {@base <> "/stat", "doc.txt", ^dev_a} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "old-root",
                    "kind" => "file",
                    "size" => 12,
                    "mtime_ns" => @newer,
                    "attestors" => [dev_a]
                  },
                  %{
                    "root" => "new-root",
                    "kind" => "file",
                    "size" => 12,
                    "mtime_ns" => new_mtime,
                    "attestors" => [dev_a]
                  }
                ]
              })

            {@base <> "/stat", "doc.txt", @cloud_origin} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "old-root",
                    "kind" => "file",
                    "size" => 12,
                    "mtime_ns" => @newer,
                    "attestors" => [dev_a]
                  }
                ]
              })

            {@base <> "/file", "doc.txt", ^dev_a} ->
              conn
              |> put_resp_header("x-synch-root", "new-root")
              |> send_resp(200, "fresh-from-a")

            {@base <> "/file", "doc.txt", @cloud_origin} ->
              :atomics.add(cloud_file_fetches, 1, 1)
              flunk("must not fetch superseded old-root from cloud-1")
          end
        end)

        assert {:ok, [%{path: "doc.txt", root: "new-root"}]} = Files.list(@drive, "")
        assert {:ok, true} = Files.dir_exists?(@drive, "")

        assert {:ok, %{root: "new-root", mtime_ns: ^new_mtime}} =
                 Files.effective_stat(@drive, "doc.txt")

        assert {:ok, "fresh-from-a", false} = Files.read(@drive, "doc.txt", 1024)
        assert :atomics.get(cloud_file_fetches, 1) == 0
      end
    end

    test "equal-mtime tie-break is deterministic and independent of /browse device order, while still preferring cloud-1 when present" do
      dev_a = "dev-a@default.comma-x.sync.test"
      dev_b = "dev-b@default.comma-x.sync.test"

      # Two devices without cloud-1: order-independent winner by {mtime_ns, hosted_tie, root, holder}.
      device_only_results =
        for devices <- [
              [device("dev-a", ["comma-drive"]), device("dev-b", ["comma-drive"])],
              [device("dev-b", ["comma-drive"]), device("dev-a", ["comma-drive"])]
            ] do
          Req.Test.stub(Salix.Drive.Files, fn conn ->
            origin = query(conn)["origin"]

            case {conn.request_path, origin} do
              {@base, _} ->
                Req.Test.json(conn, %{"enabled" => true, "devices" => devices})

              {@base <> "/ls", ^dev_a} ->
                e =
                  entry("tie.txt", "file", 6)
                  |> Map.put("root", "root-a")
                  |> Map.put("mtime_ns", @newer)
                  |> Map.put("origin", dev_a)

                Req.Test.json(conn, %{"entries" => [e], "cursor" => ""})

              {@base <> "/ls", ^dev_b} ->
                e =
                  entry("tie.txt", "file", 6)
                  |> Map.put("root", "root-z")
                  |> Map.put("mtime_ns", @newer)
                  |> Map.put("origin", dev_b)

                Req.Test.json(conn, %{"entries" => [e], "cursor" => ""})

              {@base <> "/stat", ^dev_a} ->
                Req.Test.json(conn, %{
                  "versions" => [
                    %{
                      "root" => "root-a",
                      "kind" => "file",
                      "size" => 6,
                      "mtime_ns" => @newer,
                      "attestors" => [dev_a]
                    }
                  ]
                })

              {@base <> "/stat", ^dev_b} ->
                Req.Test.json(conn, %{
                  "versions" => [
                    %{
                      "root" => "root-z",
                      "kind" => "file",
                      "size" => 6,
                      "mtime_ns" => @newer,
                      "attestors" => [dev_b]
                    }
                  ]
                })

              {@base <> "/file", ^dev_a} ->
                conn |> put_resp_header("x-synch-root", "root-a") |> send_resp(200, "from-a")

              {@base <> "/file", ^dev_b} ->
                conn |> put_resp_header("x-synch-root", "root-z") |> send_resp(200, "from-b")
            end
          end)

          {:ok, [list_entry]} = Files.list(@drive, "")
          {:ok, stat_ver} = Files.effective_stat(@drive, "tie.txt")
          {:ok, body, false} = Files.read(@drive, "tie.txt", 1024)
          {:ok, stream, _} = Files.stream(@drive, "tie.txt")
          {list_entry.root, stat_ver.root, body, IO.iodata_to_binary(Enum.to_list(stream))}
        end

      assert [
               {"root-z", "root-z", "from-b", "from-b"},
               {"root-z", "root-z", "from-b", "from-b"}
             ] = device_only_results

      # With cloud-1 also holding a live version at equal mtime_ns, both device orders prefer cloud-1.
      for devices <- [
            [
              device("dev-a", ["comma-drive"]),
              device("dev-b", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ],
            [
              device("dev-b", ["comma-drive"]),
              device("dev-a", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ]
          ] do
        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]

          case {conn.request_path, origin} do
            {@base, _} ->
              browse_status(conn, devices)

            {@base <> "/ls", o} ->
              root =
                case o do
                  ^dev_a -> "root-a"
                  ^dev_b -> "root-z"
                  @cloud_origin -> "root-cloud"
                end

              e =
                entry("tie.txt", "file", 10)
                |> Map.put("root", root)
                |> Map.put("mtime_ns", @newer)
                |> Map.put("origin", o)

              Req.Test.json(conn, %{"entries" => [e], "cursor" => ""})

            {@base <> "/stat", o} ->
              root =
                case o do
                  ^dev_a -> "root-a"
                  ^dev_b -> "root-z"
                  @cloud_origin -> "root-cloud"
                end

              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => root,
                    "kind" => "file",
                    "size" => 10,
                    "mtime_ns" => @newer,
                    "attestors" => [o]
                  }
                ]
              })

            {@base <> "/file", @cloud_origin} ->
              conn
              |> put_resp_header("x-synch-root", "root-cloud")
              |> send_resp(200, "from-cloud")

            {@base <> "/file", _other} ->
              flunk("should prefer cloud-1 on equal mtime_ns")
          end
        end)

        assert {:ok, [%{root: "root-cloud", origin: @cloud_origin}]} = Files.list(@drive, "")
        assert {:ok, %{root: "root-cloud"}} = Files.effective_stat(@drive, "tie.txt")
        assert {:ok, "from-cloud", false} = Files.read(@drive, "tie.txt", 1024)
      end
    end

    test "hidden surviving fork shadowed by retracted newer fork is consistent across all entrypoints and uses from= targeted download" do
      dev_a = "dev-a@default.comma-x.sync.test"
      dev_b = "dev-b@default.comma-x.sync.test"

      # 1) Two online holders [dev-b, cloud-1] (both orders) and both surviving attestor kinds
      #    (cloud-1 itself or offline dev-a): cloud-1 holds [c-root@100, b-root@200], dev-b retracted.
      for devices <- [
            [device("dev-b", ["comma-drive"]), device("cloud-1", ["comma-drive"])],
            [device("cloud-1", ["comma-drive"]), device("dev-b", ["comma-drive"])]
          ],
          surviving_attestor <- [@cloud_origin, dev_a] do
        file_params = :atomics.new(1, [])

        cloud_versions = [
          %{
            "root" => "c-root",
            "kind" => "file",
            "size" => 11,
            "mtime_ns" => @older,
            "seq" => 1,
            "attestors" => [surviving_attestor]
          },
          %{
            "root" => "b-root",
            "kind" => "file",
            "size" => 11,
            "mtime_ns" => @newer,
            "seq" => 2,
            "attestors" => [dev_b]
          }
        ]

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          params = query(conn)
          origin = params["origin"]
          path = params["path"]

          case {conn.request_path, path, origin} do
            {@base, _, _} ->
              browse_status(conn, devices)

            {@base <> "/ls", "", ^dev_b} ->
              Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

            {@base <> "/ls", "", @cloud_origin} ->
              assert params["all"] == "1"

              e =
                entry("hidden.txt", "file", 11)
                |> Map.put("root", "b-root")
                |> Map.put("mtime_ns", @newer)
                |> Map.put("origin", dev_b)
                |> Map.put("all", cloud_versions)

              Req.Test.json(conn, %{"entries" => [e], "cursor" => ""})

            {@base <> "/stat", "hidden.txt", ^dev_b} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "tomb-b",
                    "kind" => "tombstone",
                    "mtime_ns" => @newer + 100,
                    "seq" => 3,
                    "attestors" => [dev_b]
                  }
                ]
              })

            {@base <> "/stat", "hidden.txt", @cloud_origin} ->
              Req.Test.json(conn, %{"versions" => cloud_versions})

            {@base <> "/file", "hidden.txt", @cloud_origin} ->
              assert params["from"] == surviving_attestor
              :atomics.add(file_params, 1, 1)

              conn
              |> put_resp_header("x-synch-root", "c-root")
              |> send_resp(200, "from-c-root")
          end
        end)

        assert {:ok, [%{path: "hidden.txt", root: "c-root", origin: ^surviving_attestor}]} =
                 Files.list(@drive, "")

        assert {:ok, true} = Files.dir_exists?(@drive, "")

        assert {:ok, %{root: "c-root", mtime_ns: @older}} =
                 Files.effective_stat(@drive, "hidden.txt")

        assert {:ok, "from-c-root", false} = Files.read(@drive, "hidden.txt", 1024)

        assert {:ok, "from-c-root", false, "c-root"} =
                 Files.read_with_etag(@drive, "hidden.txt", 1024)

        assert {:ok, stream, _} = Files.stream(@drive, "hidden.txt")
        assert IO.iodata_to_binary(Enum.to_list(stream)) == "from-c-root"
        assert :atomics.get(file_params, 1) == 3
      end

      # 2) Three online holders [dev-a, dev-b, cloud-1] where BOTH dev-a and cloud-1 synced
      #    [a-root@100, b-root@200] (plus variant where dev-a returns 503 degrading to cloud-1).
      for devices <- [
            [
              device("dev-a", ["comma-drive"]),
              device("dev-b", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ],
            [
              device("dev-b", ["comma-drive"]),
              device("dev-a", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ]
          ],
          dev_a_503? <- [false, true] do
        synced_versions = [
          %{
            "root" => "a-root",
            "kind" => "file",
            "size" => 11,
            "mtime_ns" => @older,
            "seq" => 1,
            "attestors" => [dev_a]
          },
          %{
            "root" => "b-root",
            "kind" => "file",
            "size" => 11,
            "mtime_ns" => @newer,
            "seq" => 2,
            "attestors" => [dev_b]
          }
        ]

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          params = query(conn)
          origin = params["origin"]
          path = params["path"]

          case {conn.request_path, path, origin} do
            {@base, _, _} ->
              browse_status(conn, devices)

            {@base <> "/ls", "", ^dev_b} ->
              Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

            {@base <> "/ls", "", ^dev_a} when dev_a_503? ->
              send_resp(conn, 503, "down")

            {@base <> "/ls", "", o} when o in [dev_a, @cloud_origin] ->
              e =
                entry("hidden.txt", "file", 11)
                |> Map.put("root", "b-root")
                |> Map.put("mtime_ns", @newer)
                |> Map.put("origin", dev_b)
                |> Map.put("all", synced_versions)

              Req.Test.json(conn, %{"entries" => [e], "cursor" => ""})

            {@base <> "/stat", "hidden.txt", ^dev_b} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "tomb-b",
                    "kind" => "tombstone",
                    "mtime_ns" => @newer + 100,
                    "seq" => 3,
                    "attestors" => [dev_b]
                  }
                ]
              })

            {@base <> "/stat", "hidden.txt", ^dev_a} when dev_a_503? ->
              send_resp(conn, 503, "down")

            {@base <> "/stat", "hidden.txt", o} when o in [dev_a, @cloud_origin] ->
              Req.Test.json(conn, %{"versions" => synced_versions})

            {@base <> "/file", "hidden.txt", o} when o in [dev_a, @cloud_origin] ->
              assert params["from"] == dev_a

              conn
              |> put_resp_header("x-synch-root", "a-root")
              |> send_resp(200, "from-a-root")
          end
        end)

        assert {:ok, [%{path: "hidden.txt", root: "a-root", origin: ^dev_a}]} =
                 Files.list(@drive, "")

        assert {:ok, %{root: "a-root", mtime_ns: @older}} =
                 Files.effective_stat(@drive, "hidden.txt")

        assert {:ok, "from-a-root", false} = Files.read(@drive, "hidden.txt", 1024)
      end
    end

    test "partially retracted co-signed version deflates mtime_ns to surviving attestor so newer competing fork wins across list, effective_stat, and read" do
      dev_a = "dev-a@default.comma-x.sync.test"
      dev_b = "dev-b@default.comma-x.sync.test"
      dev_d = "dev-d@default.comma-x.sync.test"

      for devices <- [
            [
              device("dev-a", ["comma-drive"]),
              device("dev-b", ["comma-drive"]),
              device("dev-d", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ],
            [
              device("dev-d", ["comma-drive"]),
              device("dev-b", ["comma-drive"]),
              device("dev-a", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ]
          ] do
        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]
          path = query(conn)["path"]

          v_a = %{
            "root" => "root-x",
            "kind" => "file",
            "size" => 5,
            "mtime_ns" => 100,
            "seq" => 1,
            "attestors" => [dev_a]
          }

          v_d = %{
            "root" => "root-y",
            "kind" => "file",
            "size" => 5,
            "mtime_ns" => 200,
            "seq" => 2,
            "attestors" => [dev_d]
          }

          v_cloud = %{
            "root" => "root-x",
            "kind" => "file",
            "size" => 5,
            "mtime_ns" => 300,
            "seq" => 3,
            "attestors" => [dev_a, dev_b]
          }

          tomb_b = %{
            "root" => "tomb-b",
            "kind" => "tombstone",
            "mtime_ns" => 350,
            "seq" => 4,
            "attestors" => [dev_b]
          }

          case {conn.request_path, path, origin} do
            {@base, _, _} ->
              browse_status(conn, devices)

            {@base <> "/ls", "", ^dev_a} ->
              e =
                entry("race.txt", "file", 5)
                |> Map.put("root", "root-x")
                |> Map.put("mtime_ns", 100)
                |> Map.put("origin", dev_a)
                |> Map.put("all", [v_a])

              Req.Test.json(conn, %{"entries" => [e], "cursor" => ""})

            {@base <> "/ls", "", ^dev_b} ->
              Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

            {@base <> "/ls", "", ^dev_d} ->
              e =
                entry("race.txt", "file", 5)
                |> Map.put("root", "root-y")
                |> Map.put("mtime_ns", 200)
                |> Map.put("origin", dev_d)
                |> Map.put("all", [v_d])

              Req.Test.json(conn, %{"entries" => [e], "cursor" => ""})

            {@base <> "/ls", "", @cloud_origin} ->
              e =
                entry("race.txt", "file", 5)
                |> Map.put("root", "root-x")
                |> Map.put("mtime_ns", 300)
                |> Map.put("origin", dev_b)
                |> Map.put("all", [v_cloud])

              Req.Test.json(conn, %{"entries" => [e], "cursor" => ""})

            {@base <> "/stat", "race.txt", ^dev_a} ->
              Req.Test.json(conn, %{"versions" => [v_a]})

            {@base <> "/stat", "race.txt", ^dev_b} ->
              Req.Test.json(conn, %{"versions" => [tomb_b]})

            {@base <> "/stat", "race.txt", ^dev_d} ->
              Req.Test.json(conn, %{"versions" => [v_d]})

            {@base <> "/stat", "race.txt", @cloud_origin} ->
              Req.Test.json(conn, %{"versions" => [v_cloud]})

            {@base <> "/file", "race.txt", ^dev_d} ->
              conn |> put_resp_header("x-synch-root", "root-y") |> send_resp(200, "from-d")

            {@base <> "/file", "race.txt", other} ->
              flunk("expected winner root-y from dev-d, got fetch from #{other}")
          end
        end)

        assert {:ok, [%{path: "race.txt", root: "root-y", mtime_ns: 200, origin: ^dev_d}]} =
                 Files.list(@drive, "")

        assert {:ok, %{root: "root-y", mtime_ns: 200}} = Files.effective_stat(@drive, "race.txt")
        assert {:ok, "from-d", false} = Files.read(@drive, "race.txt", 1024)
      end
    end

    test "offline single-attestor seq causality, collapsed multi-attestor tombstone isolation, and single-leg upstream clamped order" do
      dev_a = "dev-a@default.comma-x.sync.test"
      dev_b = "dev-b@default.comma-x.sync.test"
      dev_c = "dev-c@default.comma-x.sync.test"

      devices = [
        device("dev-a", ["comma-drive"]),
        device("dev-b", ["comma-drive"]),
        device("cloud-1", ["comma-drive"])
      ]

      # 1) Offline C restored backup (seq 12, mtime 100) beats older tombstone (seq 11, mtime 200),
      #    with real attach.rs /browse/ls omitting tombstone-only paths (dev-a omits restore.txt in /ls).
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        origin = query(conn)["origin"]
        path = query(conn)["path"]

        tomb_c = %{
          "root" => "tomb-c",
          "kind" => "tombstone",
          "mtime_ns" => 200,
          "seq" => 11,
          "attestors" => [dev_c]
        }

        restored_c = %{
          "root" => "restored-c",
          "kind" => "file",
          "size" => 8,
          "mtime_ns" => 100,
          "seq" => 12,
          "attestors" => [dev_c]
        }

        case {conn.request_path, path, origin} do
          {@base, _, _} ->
            browse_status(conn, devices)

          {@base <> "/ls", "", ^dev_a} ->
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

          {@base <> "/ls", "", ^dev_b} ->
            e =
              entry("restore.txt", "file", 8)
              |> Map.put("root", "restored-c")
              |> Map.put("mtime_ns", 100)
              |> Map.put("origin", dev_c)
              |> Map.put("all", [restored_c])

            Req.Test.json(conn, %{"entries" => [e], "cursor" => ""})

          {@base <> "/ls", "", @cloud_origin} ->
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

          {@base <> "/stat", "restore.txt", ^dev_a} ->
            Req.Test.json(conn, %{"versions" => [tomb_c]})

          {@base <> "/stat", "restore.txt", ^dev_b} ->
            Req.Test.json(conn, %{"versions" => [restored_c]})

          {@base <> "/stat", "restore.txt", @cloud_origin} ->
            send_resp(conn, 404, "not_found")

          {@base <> "/file", "restore.txt", ^dev_b} ->
            conn
            |> put_resp_header("x-synch-root", "restored-c")
            |> send_resp(200, "restored")
        end
      end)

      assert {:ok, [%{path: "restore.txt", root: "restored-c", mtime_ns: 100}]} =
               Files.list(@drive, "")

      assert {:ok, true} = Files.dir_exists?(@drive, "")

      assert {:ok, %{root: "restored-c", mtime_ns: 100}} =
               Files.effective_stat(@drive, "restore.txt")

      assert {:ok, "restored", false} = Files.read(@drive, "restore.txt", 1024)

      # 2) Reverse offline C: newer tombstone (seq 12, mtime 100) retracts older write (seq 11, mtime 200)
      #    even when dev-b omits del.txt in /browse/ls (bounded /stat disambiguation suppresses it);
      #    and offline C cp -p new root (seq 12, mtime 100) supersedes old root (seq 11, mtime 200).
      for ordered_devices <- [
            [
              device("dev-a", ["comma-drive"]),
              device("dev-b", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ],
            [
              device("dev-b", ["comma-drive"]),
              device("dev-a", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ]
          ] do
        file_fetches = :atomics.new(1, [])

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]
          path = query(conn)["path"]

          old_write_c = %{
            "root" => "old-w",
            "kind" => "file",
            "size" => 5,
            "mtime_ns" => 200,
            "seq" => 11,
            "attestors" => [dev_c]
          }

          new_tomb_c = %{
            "root" => "new-tomb",
            "kind" => "tombstone",
            "mtime_ns" => 100,
            "seq" => 12,
            "attestors" => [dev_c]
          }

          old_cp_c = %{
            "root" => "old-c",
            "kind" => "file",
            "size" => 5,
            "mtime_ns" => 200,
            "seq" => 11,
            "attestors" => [dev_c]
          }

          new_cp_c = %{
            "root" => "new-c",
            "kind" => "file",
            "size" => 5,
            "mtime_ns" => 100,
            "seq" => 12,
            "attestors" => [dev_c]
          }

          case {conn.request_path, path, origin} do
            {@base, _, _} ->
              browse_status(conn, ordered_devices)

            {@base <> "/ls", "", ^dev_a} ->
              e_del =
                entry("del.txt", "file", 5)
                |> Map.put("root", "old-w")
                |> Map.put("mtime_ns", 200)
                |> Map.put("origin", dev_c)
                |> Map.put("all", [old_write_c])

              Req.Test.json(conn, %{"entries" => [e_del], "cursor" => ""})

            {@base <> "/ls", "", ^dev_b} ->
              e_cp =
                entry("cp.txt", "file", 5)
                |> Map.put("root", "new-c")
                |> Map.put("mtime_ns", 100)
                |> Map.put("origin", dev_c)
                |> Map.put("all", [new_cp_c])

              Req.Test.json(conn, %{"entries" => [e_cp], "cursor" => ""})

            {@base <> "/ls", "", @cloud_origin} ->
              e_cp =
                entry("cp.txt", "file", 5)
                |> Map.put("root", "old-c")
                |> Map.put("mtime_ns", 200)
                |> Map.put("origin", dev_c)
                |> Map.put("all", [old_cp_c])

              Req.Test.json(conn, %{"entries" => [e_cp], "cursor" => ""})

            {@base <> "/ls", "del_only", ^dev_a} ->
              e_del =
                entry("del_only/del.txt", "file", 5)
                |> Map.put("name", "del.txt")
                |> Map.put("root", "old-w")
                |> Map.put("mtime_ns", 200)
                |> Map.put("origin", dev_c)
                |> Map.put("all", [old_write_c])

              Req.Test.json(conn, %{"entries" => [e_del], "cursor" => ""})

            {@base <> "/ls", "del_only", o} when o in [dev_b, @cloud_origin] ->
              Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

            {@base <> "/stat", p, ^dev_a} when p in ["del.txt", "del_only/del.txt"] ->
              Req.Test.json(conn, %{"versions" => [old_write_c]})

            {@base <> "/stat", p, ^dev_b} when p in ["del.txt", "del_only/del.txt"] ->
              Req.Test.json(conn, %{"versions" => [new_tomb_c]})

            {@base <> "/stat", p, @cloud_origin} when p in ["del.txt", "del_only/del.txt"] ->
              send_resp(conn, 404, "not_found")

            {@base <> "/stat", "cp.txt", ^dev_a} ->
              send_resp(conn, 404, "not_found")

            {@base <> "/stat", "cp.txt", ^dev_b} ->
              Req.Test.json(conn, %{"versions" => [new_cp_c]})

            {@base <> "/stat", "cp.txt", @cloud_origin} ->
              Req.Test.json(conn, %{"versions" => [old_cp_c]})

            {@base <> "/file", p, _} when p in ["del.txt", "del_only/del.txt"] ->
              :atomics.add(file_fetches, 1, 1)
              flunk("must not fetch retracted #{p}")

            {@base <> "/file", "cp.txt", ^dev_b} ->
              conn |> put_resp_header("x-synch-root", "new-c") |> send_resp(200, "new-cp")

            {@base <> "/file", "cp.txt", @cloud_origin} ->
              flunk("must not fetch superseded old-c")
          end
        end)

        assert {:ok, [%{path: "cp.txt", root: "new-c"}]} = Files.list(@drive, "")
        assert {:ok, []} = Files.list(@drive, "del_only")
        assert {:ok, false} = Files.dir_exists?(@drive, "del_only")
        assert {:ok, :deleted} = Files.effective_stat(@drive, "del.txt")
        assert {:ok, :deleted} = Files.effective_stat(@drive, "del_only/del.txt")
        assert {:error, :not_found} = Files.read(@drive, "del.txt", 1024)
        assert {:error, :not_found} = Files.read(@drive, "del_only/del.txt", 1024)
        assert :atomics.get(file_fetches, 1) == 0
        assert {:ok, %{root: "new-c", mtime_ns: 100}} = Files.effective_stat(@drive, "cp.txt")
        assert {:ok, "new-cp", false} = Files.read(@drive, "cp.txt", 1024)
      end

      # 3) Collapsed multi-attestor tombstone [dev-b, dev-c] (seq 99, mtime 9000) must NOT kill
      #    offline dev-c's live file (seq 6, mtime 2000) on dev-a (even when dev-b omits iso.txt in /ls);
      #    and single-leg upstream clamped order preserves tail version over future-mtime predecessor.
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        origin = query(conn)["origin"]
        path = query(conn)["path"]

        live_c = %{
          "root" => "live-c",
          "kind" => "file",
          "size" => 6,
          "mtime_ns" => 2_000,
          "seq" => 6,
          "attestors" => [dev_c]
        }

        collapsed_tomb = %{
          "root" => "collapsed-tomb",
          "kind" => "tombstone",
          "mtime_ns" => 9_000,
          "seq" => 99,
          "attestors" => [dev_b, dev_c]
        }

        clamped_versions = [
          %{
            "root" => "future-root",
            "kind" => "file",
            "size" => 6,
            "mtime_ns" => 9_999_999_999,
            "seq" => 1,
            "attestors" => [dev_a]
          },
          %{
            "root" => "clamped-tail",
            "kind" => "file",
            "size" => 6,
            "mtime_ns" => 500,
            "seq" => 2,
            "attestors" => [dev_b]
          }
        ]

        case {conn.request_path, path, origin} do
          {@base, _, _} ->
            browse_status(conn, devices)

          {@base <> "/ls", "", ^dev_a} ->
            e_iso =
              entry("iso.txt", "file", 6)
              |> Map.put("root", "live-c")
              |> Map.put("mtime_ns", 2_000)
              |> Map.put("origin", dev_c)
              |> Map.put("all", [live_c])

            e_clamp =
              entry("clamped.txt", "file", 6)
              |> Map.put("root", "clamped-tail")
              |> Map.put("mtime_ns", 500)
              |> Map.put("origin", dev_b)
              |> Map.put("all", clamped_versions)

            Req.Test.json(conn, %{"entries" => [e_clamp, e_iso], "cursor" => ""})

          {@base <> "/ls", "", ^dev_b} ->
            e_clamp =
              entry("clamped.txt", "file", 6)
              |> Map.put("root", "clamped-tail")
              |> Map.put("mtime_ns", 500)
              |> Map.put("origin", dev_b)
              |> Map.put("all", clamped_versions)

            Req.Test.json(conn, %{"entries" => [e_clamp], "cursor" => ""})

          {@base <> "/ls", "", @cloud_origin} ->
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

          {@base <> "/stat", "iso.txt", ^dev_a} ->
            Req.Test.json(conn, %{"versions" => [live_c]})

          {@base <> "/stat", "iso.txt", ^dev_b} ->
            Req.Test.json(conn, %{"versions" => [collapsed_tomb]})

          {@base <> "/stat", "iso.txt", @cloud_origin} ->
            send_resp(conn, 404, "not_found")

          {@base <> "/file", "iso.txt", ^dev_a} ->
            conn |> put_resp_header("x-synch-root", "live-c") |> send_resp(200, "live-c")

          {@base <> "/stat", "clamped.txt", o} when o in [dev_a, dev_b] ->
            Req.Test.json(conn, %{"versions" => clamped_versions})

          {@base <> "/stat", "clamped.txt", @cloud_origin} ->
            send_resp(conn, 404, "not_found")

          {@base <> "/file", "clamped.txt", o} when o in [dev_a, dev_b] ->
            conn
            |> put_resp_header("x-synch-root", "clamped-tail")
            |> send_resp(200, "clamped")
        end
      end)

      assert {:ok,
              [%{path: "clamped.txt", root: "clamped-tail"}, %{path: "iso.txt", root: "live-c"}]} =
               Files.list(@drive, "")

      assert {:ok, %{root: "live-c", mtime_ns: 2_000}} = Files.effective_stat(@drive, "iso.txt")
      assert {:ok, "live-c", false} = Files.read(@drive, "iso.txt", 1024)

      assert {:ok, %{root: "clamped-tail", mtime_ns: 500}} =
               Files.effective_stat(@drive, "clamped.txt")

      assert {:ok, "clamped", false} = Files.read(@drive, "clamped.txt", 1024)
    end

    test "bounded offline-attestor /stat disambiguation enforces probe budget, short-circuits dir_exists?, and fails closed on 503" do
      dev_a = "dev-a@default.comma-x.sync.test"
      dev_b = "dev-b@default.comma-x.sync.test"
      dev_c = "dev-c@default.comma-x.sync.test"

      devices = [
        device("dev-a", ["comma-drive"]),
        device("dev-b", ["comma-drive"])
      ]

      offline_entries =
        for i <- 1..3 do
          v = %{
            "root" => "r-#{i}",
            "kind" => "file",
            "size" => 4,
            "mtime_ns" => 100 + i,
            "seq" => 1,
            "attestors" => [dev_c]
          }

          entry("f#{i}.txt", "file", 4)
          |> Map.put("root", "r-#{i}")
          |> Map.put("mtime_ns", 100 + i)
          |> Map.put("origin", dev_c)
          |> Map.put("all", [v])
        end

      # 1) Budget exceeded on 3rd file in list (only 2 dev-b /stat calls made).
      stat_hits = :atomics.new(1, [])

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        origin = query(conn)["origin"]

        case {conn.request_path, origin} do
          {@base, _} ->
            Req.Test.json(conn, %{"enabled" => true, "devices" => devices})

          {@base <> "/ls", ^dev_a} ->
            Req.Test.json(conn, %{"entries" => offline_entries, "cursor" => ""})

          {@base <> "/ls", ^dev_b} ->
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

          {@base <> "/stat", ^dev_b} ->
            :atomics.add(stat_hits, 1, 1)
            send_resp(conn, 404, "not_found")
        end
      end)

      assert {:error, {:retryable, :offline_probe_budget_exceeded}} =
               Files.list(@drive, "", max_offline_stat_probes: 2)

      assert :atomics.get(stat_hits, 1) == 2

      # 2) dir_exists? short-circuits on 1st live file with exactly 1 dev-b /stat call.
      :atomics.put(stat_hits, 1, 0)
      assert {:ok, true} = Files.dir_exists?(@drive, "", max_offline_stat_probes: 2)
      assert :atomics.get(stat_hits, 1) == 1

      # 3) dir_exists? hits budget exceeded when first 2 files are retracted by tombstones on dev-b.
      :atomics.put(stat_hits, 1, 0)

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        origin = query(conn)["origin"]

        case {conn.request_path, origin} do
          {@base, _} ->
            Req.Test.json(conn, %{"enabled" => true, "devices" => devices})

          {@base <> "/ls", ^dev_a} ->
            Req.Test.json(conn, %{"entries" => offline_entries, "cursor" => ""})

          {@base <> "/ls", ^dev_b} ->
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

          {@base <> "/stat", ^dev_b} ->
            :atomics.add(stat_hits, 1, 1)

            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "tomb-c",
                  "kind" => "tombstone",
                  "mtime_ns" => 500,
                  "seq" => 2,
                  "attestors" => [dev_c]
                }
              ]
            })
        end
      end)

      assert {:error, {:retryable, :offline_probe_budget_exceeded}} =
               Files.dir_exists?(@drive, "", max_offline_stat_probes: 2)

      assert :atomics.get(stat_hits, 1) == 2

      # 4) Disambiguation /stat returning 503 fails closed in both list and dir_exists?.
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        origin = query(conn)["origin"]

        case {conn.request_path, origin} do
          {@base, _} ->
            Req.Test.json(conn, %{"enabled" => true, "devices" => devices})

          {@base <> "/ls", ^dev_a} ->
            Req.Test.json(conn, %{"entries" => [hd(offline_entries)], "cursor" => ""})

          {@base <> "/ls", ^dev_b} ->
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

          {@base <> "/stat", ^dev_b} ->
            send_resp(conn, 503, "upstream down")
        end
      end)

      assert {:error, {:retryable, {:status, 503}}} = Files.list(@drive, "")
      assert {:error, {:retryable, {:status, 503}}} = Files.dir_exists?(@drive, "")

      # 5) Two omitted legs (dev-b + cloud-1) charge budget per actual /stat request,
      #    and shared walk_opts accumulates budget across sibling directories d1 and d2.
      three_devices = [
        device("dev-a", ["comma-drive"]),
        device("dev-b", ["comma-drive"]),
        device("cloud-1", ["comma-drive"])
      ]

      :atomics.put(stat_hits, 1, 0)

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        origin = query(conn)["origin"]
        path = query(conn)["path"]

        case {conn.request_path, path, origin} do
          {@base, _, _} ->
            browse_status(conn, three_devices)

          {@base <> "/ls", "d1", ^dev_a} ->
            e =
              entry("d1/a.txt", "file", 4)
              |> Map.put("name", "a.txt")
              |> Map.put("root", "r-d1")
              |> Map.put("origin", dev_c)

            Req.Test.json(conn, %{"entries" => [e], "cursor" => ""})

          {@base <> "/ls", "d2", ^dev_a} ->
            e =
              entry("d2/b.txt", "file", 4)
              |> Map.put("name", "b.txt")
              |> Map.put("root", "r-d2")
              |> Map.put("origin", dev_c)

            Req.Test.json(conn, %{"entries" => [e], "cursor" => ""})

          {@base <> "/ls", p, o} when p in ["d1", "d2"] and o in [dev_b, @cloud_origin] ->
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

          {@base <> "/stat", _p, o} when o in [dev_b, @cloud_origin] ->
            :atomics.add(stat_hits, 1, 1)
            send_resp(conn, 404, "not_found")
        end
      end)

      # 2 omitted legs × 1 file in d1 = 2 /stat calls; max_offline_stat_probes: 3 allows d1 (2)
      # and fails on the 2nd omitted leg of d2 (4th request > 3) with exactly 3 actual /stat calls.
      walk_opts = Files.new_walk_opts(@drive)

      assert {:ok, [%{path: "d1/a.txt"}]} =
               Files.list(@drive, "d1", walk_opts ++ [max_offline_stat_probes: 3])

      assert {:error, {:retryable, :offline_probe_budget_exceeded}} =
               Files.list(@drive, "d2", walk_opts ++ [max_offline_stat_probes: 3])

      assert :atomics.get(stat_hits, 1) == 3

      # 6) Omitted leg syncing a newer live version between /ls and disambiguation /stat
      #    synthesizes a complete 8-key entry without BadMapError in both device orders.
      for ordered_devices <- [
            [device("dev-a", ["comma-drive"]), device("dev-b", ["comma-drive"])],
            [device("dev-b", ["comma-drive"]), device("dev-a", ["comma-drive"])]
          ] do
        old_v = %{
          "root" => "old-r",
          "kind" => "file",
          "size" => 3,
          "mtime_ns" => 100,
          "seq" => 11,
          "attestors" => [dev_c]
        }

        new_v = %{
          "root" => "new-r",
          "kind" => "file",
          "size" => 9,
          "mtime_ns" => 200,
          "seq" => 12,
          "attestors" => [dev_c]
        }

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]
          path = query(conn)["path"]

          case {conn.request_path, path, origin} do
            {@base, _, _} ->
              Req.Test.json(conn, %{"enabled" => true, "devices" => ordered_devices})

            {@base <> "/ls", "", ^dev_a} ->
              e =
                entry("sync_race.txt", "file", 3)
                |> Map.put("root", "old-r")
                |> Map.put("mtime_ns", 100)
                |> Map.put("origin", dev_c)
                |> Map.put("all", [old_v])

              Req.Test.json(conn, %{"entries" => [e], "cursor" => ""})

            {@base <> "/ls", "", ^dev_b} ->
              Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

            {@base <> "/stat", "sync_race.txt", ^dev_b} ->
              Req.Test.json(conn, %{"versions" => [new_v]})
          end
        end)

        assert {:ok, [out]} = Files.list(@drive, "")

        assert out == %{
                 name: "sync_race.txt",
                 path: "sync_race.txt",
                 kind: "file",
                 size: 9,
                 mtime_ns: 200,
                 versions: 1,
                 root: "new-r",
                 origin: dev_c
               }

        assert {:ok, true} = Files.dir_exists?(@drive, "")
      end

      # 7) dir_exists?/3 enforces deadline_ms across paginated /browse/ls fetches.
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        origin = query(conn)["origin"]
        cursor = query(conn)["cursor"]

        case {conn.request_path, origin, cursor} do
          {@base, _, _} ->
            Req.Test.json(conn, %{"enabled" => true, "devices" => devices})

          {@base <> "/ls", ^dev_a, nil} ->
            Req.Test.json(conn, %{
              "entries" => [entry("paged/a.txt", "tombstone", 0)],
              "cursor" => "p2"
            })

          {@base <> "/ls", ^dev_b, nil} ->
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

          {@base <> "/ls", ^dev_a, "p2"} ->
            SystemsClock.advance(60)

            Req.Test.json(conn, %{
              "entries" => [entry("paged/b.txt", "file", 5) |> Map.put("origin", dev_a)],
              "cursor" => ""
            })
        end
      end)

      paged_opts = Files.new_walk_opts(@drive, walk_timeout: 50)

      assert {:error, {:retryable, :walk_timeout}} =
               Files.dir_exists?(@drive, "paged", paged_opts)
    end

    test "trailing unrelated tombstone on cloud-1 preserves is_default_on_leg? hosted tie-break without from=" do
      dev_c = "dev-c@default.comma-x.sync.test"
      dev_d = "dev-d@default.comma-x.sync.test"

      for devices <- [
            [device("dev-d", ["comma-drive"]), device("cloud-1", ["comma-drive"])],
            [device("cloud-1", ["comma-drive"]), device("dev-d", ["comma-drive"])]
          ],
          trailing_tomb? <- [false, true] do
        cloud_live = %{
          "root" => "root-11",
          "kind" => "file",
          "size" => 10,
          "mtime_ns" => 100,
          "seq" => 1,
          "attestors" => [@cloud_origin]
        }

        cloud_tomb = %{
          "root" => "tomb-c",
          "kind" => "tombstone",
          "mtime_ns" => 200,
          "seq" => 2,
          "attestors" => [dev_c]
        }

        cloud_versions = if trailing_tomb?, do: [cloud_live, cloud_tomb], else: [cloud_live]

        dev_d_live = %{
          "root" => "root-ff",
          "kind" => "file",
          "size" => 10,
          "mtime_ns" => 100,
          "seq" => 1,
          "attestors" => [dev_d]
        }

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          params = query(conn)
          origin = params["origin"]
          path = params["path"]

          case {conn.request_path, path, origin} do
            {@base, _, _} ->
              browse_status(conn, devices)

            {@base <> "/ls", "", @cloud_origin} ->
              e =
                entry("tie-tomb.txt", "file", 10)
                |> Map.put("root", "root-11")
                |> Map.put("mtime_ns", 100)
                |> Map.put("origin", @cloud_origin)
                |> Map.put("all", cloud_versions)

              Req.Test.json(conn, %{"entries" => [e], "cursor" => ""})

            {@base <> "/ls", "", ^dev_d} ->
              e =
                entry("tie-tomb.txt", "file", 10)
                |> Map.put("root", "root-ff")
                |> Map.put("mtime_ns", 100)
                |> Map.put("origin", dev_d)
                |> Map.put("all", [dev_d_live])

              Req.Test.json(conn, %{"entries" => [e], "cursor" => ""})

            {@base <> "/stat", "tie-tomb.txt", @cloud_origin} ->
              Req.Test.json(conn, %{"versions" => cloud_versions})

            {@base <> "/stat", "tie-tomb.txt", ^dev_d} ->
              Req.Test.json(conn, %{"versions" => [dev_d_live]})

            {@base <> "/file", "tie-tomb.txt", @cloud_origin} ->
              assert params["from"] == nil

              conn
              |> put_resp_header("x-synch-root", "root-11")
              |> send_resp(200, "from-cloud")

            {@base <> "/file", "tie-tomb.txt", ^dev_d} ->
              flunk("cloud-1 should win equal-mtime tie-break over dev-d")
          end
        end)

        assert {:ok, [%{path: "tie-tomb.txt", root: "root-11", origin: @cloud_origin}]} =
                 Files.list(@drive, "")

        assert {:ok, true} = Files.dir_exists?(@drive, "")

        assert {:ok, %{root: "root-11", mtime_ns: 100}} =
                 Files.effective_stat(@drive, "tie-tomb.txt")

        assert {:ok, "from-cloud", false} = Files.read(@drive, "tie-tomb.txt", 1024)

        assert {:ok, "from-cloud", false, "root-11"} =
                 Files.read_with_etag(@drive, "tie-tomb.txt", 1024)

        assert {:ok, stream, _} = Files.stream(@drive, "tie-tomb.txt")
        assert IO.iodata_to_binary(Enum.to_list(stream)) == "from-cloud"
      end
    end

    test "effective_stat uses dual-view selection and requires explicit hosted attestor to beat a tombstone" do
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        hosted? = query(conn)["origin"] == @cloud_origin

        case {conn.request_path, query(conn)["path"], hosted?} do
          {@base, _, _} ->
            two_holders(conn)

          {@base <> "/stat", "recreated.md", false} ->
            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "tomb",
                  "kind" => "tombstone",
                  "mtime_ns" => @older,
                  "attestors" => ["win-1@default.comma-x.sync.test"]
                }
              ]
            })

          {@base <> "/stat", "recreated.md", true} ->
            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "cloud-new",
                  "kind" => "file",
                  "size" => 9,
                  "mtime_ns" => @newer,
                  "attestors" => [@cloud_origin]
                }
              ]
            })

          {@base <> "/stat", "unattested.md", false} ->
            Req.Test.json(conn, %{
              "versions" => [
                %{"root" => "tomb", "kind" => "tombstone", "mtime_ns" => @older}
              ]
            })

          {@base <> "/stat", "unattested.md", true} ->
            Req.Test.json(conn, %{
              "versions" => [
                %{"root" => "mystery", "kind" => "file", "mtime_ns" => @newer, "attestors" => []}
              ]
            })
        end
      end)

      assert {:ok, %{root: "cloud-new", kind: "file", size: 9}} =
               Files.effective_stat(@drive, "recreated.md")

      assert {:ok, :deleted} = Files.effective_stat(@drive, "unattested.md")
    end

    test "check_movable inspects all live versions across views and fails closed on upstream error" do
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case {conn.request_path, query(conn)["path"]} do
          {@base, _} ->
            browse_status(conn, [device("cloud-1", ["comma-drive"])])

          {@base <> "/stat", "mixed.md"} ->
            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "r-cloud",
                  "kind" => "file",
                  "mtime_ns" => @newer,
                  "attestors" => [@cloud_origin]
                },
                %{
                  "root" => "r-device",
                  "kind" => "file",
                  "mtime_ns" => @older,
                  "attestors" => ["win-1@default.comma-x.sync.test"]
                }
              ]
            })

          {@base <> "/stat", "hosted-only.md"} ->
            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "r-cloud",
                  "kind" => "file",
                  "mtime_ns" => @newer,
                  "attestors" => [@cloud_origin]
                }
              ]
            })

          {@base <> "/stat", "err.md"} ->
            send_resp(conn, 500, "internal: boom")
        end
      end)

      assert {:error, :device_published} = Files.check_movable(@drive, "mixed.md")
      assert :ok = Files.check_movable(@drive, "hosted-only.md")
      assert {:error, {:retryable, {:status, 500}}} = Files.check_movable(@drive, "err.md")
    end

    test "check_movable checks both holders with single /browse and fails closed on /browse 503" do
      browse_calls = :atomics.new(1, [])
      local_stat_calls = :atomics.new(1, [])
      hosted_stat_calls = :atomics.new(1, [])

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        hosted? = query(conn)["origin"] == @cloud_origin

        case {conn.request_path, query(conn)["path"], hosted?} do
          {@base, _, _} ->
            :atomics.add(browse_calls, 1, 1)
            two_holders(conn)

          # Default view only shows hosted attestor; hosted view holds the device attestor.
          {@base <> "/stat", "dual-device.md", false} ->
            :atomics.add(local_stat_calls, 1, 1)

            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "r-cloud",
                  "kind" => "file",
                  "mtime_ns" => @newer,
                  "attestors" => [@cloud_origin]
                }
              ]
            })

          {@base <> "/stat", "dual-device.md", true} ->
            :atomics.add(hosted_stat_calls, 1, 1)

            Req.Test.json(conn, %{
              "versions" => [
                %{
                  "root" => "r-dev",
                  "kind" => "file",
                  "mtime_ns" => @older,
                  "attestors" => ["win-1@default.comma-x.sync.test"]
                }
              ]
            })
        end
      end)

      assert {:error, :device_published} = Files.check_movable(@drive, "dual-device.md")
      assert :atomics.get(browse_calls, 1) == 1
      assert :atomics.get(local_stat_calls, 1) == 1
      assert :atomics.get(hosted_stat_calls, 1) == 1

      stat_calls_on_503 = :atomics.new(1, [])

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case conn.request_path do
          @base ->
            send_resp(conn, 503, "browse unavailable")

          @base <> "/stat" ->
            :atomics.add(stat_calls_on_503, 1, 1)
            Req.Test.json(conn, %{"versions" => []})
        end
      end)

      assert {:error, {:retryable, {:status, 503}}} =
               Files.check_movable(@drive, "dual-device.md")

      assert :atomics.get(stat_calls_on_503, 1) == 0
    end

    test "dir_exists? dual-view steps cursors incrementally without false positives on cross-page tombstones" do
      local_p0_calls = :atomics.new(1, [])

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        hosted? = query(conn)["origin"] == @cloud_origin
        cursor = query(conn)["cursor"]

        case {conn.request_path, query(conn)["path"], hosted?, cursor} do
          {@base, _, _, _} ->
            two_holders(conn)

          # Cross-page tombstone override: hosted has stale "b.md", local page 0 has "a.md" tombstone,
          # local page 1 has "b.md" tombstone -> must not return true prematurely!
          {@base <> "/ls", "dead-dir", false, nil} ->
            :atomics.add(local_p0_calls, 1, 1)

            Req.Test.json(conn, %{
              "entries" => [Map.put(entry("a.md", "tombstone", 0), "mtime_ns", 0)],
              "cursor" => "p2"
            })

          {@base <> "/ls", "dead-dir", false, "p2"} ->
            Req.Test.json(conn, %{
              "entries" => [Map.put(entry("b.md", "tombstone", 0), "mtime_ns", 0)],
              "cursor" => ""
            })

          {@base <> "/ls", "dead-dir", true, nil} ->
            Req.Test.json(conn, %{
              "entries" => [
                entry("b.md", "file", 5)
                |> Map.put("origin", "win-1@default.comma-x.sync.test")
                |> Map.put("mtime_ns", @newer)
              ],
              "cursor" => ""
            })

          # Cross-page live entry: local page 0 all tombstones, page 1 has live "c.md".
          {@base <> "/ls", "live-dir", false, nil} ->
            Req.Test.json(conn, %{
              "entries" => [entry("a.md", "tombstone", 0)],
              "cursor" => "p2"
            })

          {@base <> "/ls", "live-dir", false, "p2"} ->
            Req.Test.json(conn, %{
              "entries" => [entry("c.md", "file", 3)],
              "cursor" => ""
            })

          {@base <> "/ls", "live-dir", true, nil} ->
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

          {@base <> "/stat", "c.md", true, nil} ->
            send_resp(conn, 404, "not_found")
        end
      end)

      assert {:ok, false} = Files.dir_exists?(@drive, "dead-dir")
      # Page 0 was fetched exactly once (not re-fetched from scratch).
      assert :atomics.get(local_p0_calls, 1) == 1
      assert {:ok, true} = Files.dir_exists?(@drive, "live-dir")

      # Stalled/duplicate cursor on local side while hosted has a file past local's frontier
      # must return {:error, :too_large} rather than falsely claiming {:ok, true}.
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        hosted? = query(conn)["origin"] == @cloud_origin
        cursor = query(conn)["cursor"]

        case {conn.request_path, hosted?, cursor} do
          {@base, _, _} ->
            two_holders(conn)

          {@base <> "/ls", false, nil} ->
            Req.Test.json(conn, %{
              "entries" => [Map.put(entry("a.md", "tombstone", 0), "mtime_ns", 0)],
              "cursor" => "stuck"
            })

          {@base <> "/ls", false, "stuck"} ->
            Req.Test.json(conn, %{
              "entries" => [Map.put(entry("a.md", "tombstone", 0), "mtime_ns", 0)],
              "cursor" => "stuck"
            })

          {@base <> "/ls", true, nil} ->
            Req.Test.json(conn, %{
              "entries" => [
                entry("z.md", "file", 5)
                |> Map.put("origin", "win-1@default.comma-x.sync.test")
                |> Map.put("mtime_ns", @newer)
              ],
              "cursor" => ""
            })
        end
      end)

      assert {:error, :too_large} = Files.dir_exists?(@drive, "stalled-dir")
    end

    test "list surfaces hosted global error instead of swallowing it as local not_found" do
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case {conn.request_path, query(conn)["origin"]} do
          {@base, _} -> two_holders(conn)
          {@base <> "/ls", @device_origin} -> send_resp(conn, 404, "not_found")
          {@base <> "/ls", @cloud_origin} -> send_resp(conn, 503, "daemon timeout")
        end
      end)

      assert {:error, {:retryable, {:status, 503}}} = Files.list(@drive, "sub")
    end

    test "dir_exists? paginates past an all-tombstone first page when cursor is present" do
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case {conn.request_path, query(conn)["cursor"]} do
          {@base, _} ->
            browse_status(conn, [device("cloud-1", ["comma-drive"])])

          {@base <> "/ls", nil} ->
            Req.Test.json(conn, %{
              "entries" => [entry("dead.md", "tombstone", 0)],
              "cursor" => "p2"
            })

          {@base <> "/ls", "p2"} ->
            Req.Test.json(conn, %{
              "entries" => [entry("alive.md", "file", 3)],
              "cursor" => ""
            })
        end
      end)

      assert {:ok, true} = Files.dir_exists?(@drive, "docs")
    end

    test "a file neither has is not found" do
      two_views(nil, nil)

      assert {:error, :not_found} = Files.read(@drive, "a.md", 1024)
      assert {:ok, []} = Files.list(@drive, "")
    end

    test "with one holder the control plane's pick is the only request" do
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        assert query(conn)["origin"] == nil

        case conn.request_path do
          @base -> browse_status(conn, [device("cloud-1", ["comma-drive"]), device("win-1", [])])
          @base <> "/file" -> send_resp(conn, 200, "only")
        end
      end)

      assert {:ok, "only", false} = Files.read(@drive, "a.md", 1024)
    end

    test "a hosted replica that fails leaves the device's answer" do
      for status <- [500, 502, 503] do
        Req.Test.stub(Salix.Drive.Files, fn conn ->
          case {conn.request_path, query(conn)["origin"]} do
            {@base, _} ->
              two_holders(conn)

            {_path, @cloud_origin} ->
              send_resp(conn, status, "internal: boom")

            {@base <> "/stat", @device_origin} ->
              versions_at(conn, @older)

            {@base <> "/file", @device_origin} ->
              send_resp(conn, 200, "from device")

            {@base <> "/ls", @device_origin} ->
              Req.Test.json(conn, %{"entries" => [entry("a.md", "file", 1)], "cursor" => ""})
          end
        end)

        assert {:ok, "from device", false} = Files.read(@drive, "a.md", 1024)
        assert {:ok, [%{name: "a.md"}]} = Files.list(@drive, "")
      end
    end

    test "a device that fails leaves the hosted replica's answer" do
      for status <- [500, 502, 503] do
        Req.Test.stub(Salix.Drive.Files, fn conn ->
          case {conn.request_path, query(conn)["origin"]} do
            {@base, _} ->
              two_holders(conn)

            {_path, @device_origin} ->
              send_resp(conn, status, "internal: boom")

            {@base <> "/stat", @cloud_origin} ->
              versions_at(conn, @older)

            {@base <> "/file", @cloud_origin} ->
              send_resp(conn, 200, "from cloud")

            {@base <> "/ls", @cloud_origin} ->
              Req.Test.json(conn, %{"entries" => [entry("a.md", "file", 1)], "cursor" => ""})
          end
        end)

        assert {:ok, "from cloud", false} = Files.read(@drive, "a.md", 1024)
        assert {:ok, [%{name: "a.md"}]} = Files.list(@drive, "")
      end
    end

    test "a refusal of the whole network is not answered from the other view" do
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case {conn.request_path, query(conn)["origin"]} do
          {@base, _} ->
            two_holders(conn)

          {@base <> "/ls", @cloud_origin} ->
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})

          {@base <> "/ls", @device_origin} ->
            send_resp(conn, 401, "unauthorized")
        end
      end)

      assert {:error, :auth} = Files.list(@drive, "")
    end
  end

  test "list follows the cursor and carries the bearer, space and path" do
    Req.Test.stub(Salix.Drive.Files, fn
      %{request_path: @base} = conn ->
        browse_status(conn, [])

      conn ->
        assert conn.method == "GET"
        assert conn.request_path == @base <> "/ls"
        assert get_req_header(conn, "authorization") == ["Bearer synch_token"]
        params = query(conn)
        assert params["space"] == "comma-drive"
        assert params["path"] == "docs"

        case params["cursor"] do
          nil ->
            Req.Test.json(conn, %{
              "entries" => [entry("a.txt", "file", 3), entry("sub", "dir", 0)],
              "cursor" => "page2"
            })

          "page2" ->
            Req.Test.json(conn, %{"entries" => [entry("b.txt", "file", 4)], "cursor" => ""})
        end
    end)

    assert {:ok, entries} = Files.list(@drive, "docs")
    assert Enum.map(entries, & &1.name) == ["a.txt", "sub", "b.txt"]
    assert Enum.map(entries, & &1.kind) == ["file", "dir", "file"]
    assert hd(entries).size == 3
    assert hd(entries).mtime_ns == 1_756_800_000_000_000_000
  end

  test "a refused listing is classified" do
    Req.Test.stub(Salix.Drive.Files, fn conn ->
      conn
      |> put_status(409)
      |> Req.Test.json(%{"error" => %{"code" => "browse-disabled", "message" => "off"}})
    end)

    assert {:error, :browse_disabled} = Files.list(@drive, "")
  end

  test "read returns the bytes and says whether they were cut short" do
    Req.Test.stub(Salix.Drive.Files, fn
      %{request_path: @base} = conn ->
        browse_status(conn, [])

      conn ->
        assert conn.request_path == @base <> "/file"
        assert query(conn)["path"] == "notes/hello.txt"

        conn
        |> put_resp_header("content-length", "11")
        |> send_resp(200, "hello world")
    end)

    assert {:ok, "hello world", false} = Files.read(@drive, "notes/hello.txt", 1024)
    assert {:ok, "hello", true} = Files.read(@drive, "notes/hello.txt", 5)
  end

  test "a missing file reads as not_found from the file route's plain text" do
    Req.Test.stub(Salix.Drive.Files, fn conn ->
      send_resp(conn, 404, "not_found: no such path")
    end)

    assert {:error, :not_found} = Files.read(@drive, "gone.txt", 1024)
    assert {:error, :not_found} = Files.stream(@drive, "gone.txt")
  end

  test "a space without a holder is unavailable, while other 503s remain retryable" do
    Req.Test.stub(Salix.Drive.Files, fn conn ->
      send_resp(conn, 503, "no attached daemon holds comma-drive\n")
    end)

    assert {:error, :no_device_attached} = Files.read(@drive, "Comma/Notebook.md", 1024)
    assert {:error, :no_device_attached} = Files.stream(@drive, "Comma/Notebook.md")

    Req.Test.stub(Salix.Drive.Files, fn conn ->
      send_resp(conn, 503, "the daemon did not answer in time\n")
    end)

    assert {:error, {:retryable, {:status, 503}}} =
             Files.read(@drive, "Comma/Notebook.md", 1024)
  end

  test "stream yields the body and its size" do
    Req.Test.stub(Salix.Drive.Files, fn conn ->
      conn
      |> put_resp_header("content-length", "6")
      |> send_resp(200, "abcdef")
    end)

    assert {:ok, stream, 6} = Files.stream(@drive, "f.bin")
    assert IO.iodata_to_binary(Enum.to_list(stream)) == "abcdef"
  end

  test "write PUTs the body with its length and conditions, and returns the version" do
    Req.Test.stub(Salix.Drive.Files, fn conn ->
      assert conn.method == "PUT"
      assert conn.request_path == @base <> "/file"
      assert query(conn) == %{"space" => "comma-drive", "path" => "out/report.md"}
      assert get_req_header(conn, "content-length") == ["5"]
      assert get_req_header(conn, "if-none-match") == ["*"]
      {:ok, "hello", conn} = read_body(conn)

      Req.Test.json(conn, %{
        "device" => "cloud-1",
        "origin" => "cloud-1@default.comma-x.sync.test",
        "space" => "comma-drive",
        "path" => "out/report.md",
        "root" => "3e0c",
        "size" => 5,
        "seq" => 42,
        "mtime_ns" => 1
      })
    end)

    assert {:ok, %{root: "3e0c", size: 5, seq: 42}} =
             Files.write(@drive, "out/report.md", "hello", 5, if_none_match: true)
  end

  test "write streams an enumerable body" do
    Req.Test.stub(Salix.Drive.Files, fn conn ->
      assert get_req_header(conn, "content-length") == ["6"]
      {:ok, "abcdef", conn} = read_body(conn)
      Req.Test.json(conn, %{"root" => "r", "size" => 6, "seq" => 1})
    end)

    assert {:ok, %{root: "r", size: 6}} = Files.write(@drive, "s.bin", ["abc", "def"], 6)
  end

  test "a write the hosted replica cannot take is classified from plain text" do
    Req.Test.stub(Salix.Drive.Files, fn conn ->
      send_resp(conn, 503, "no-cloud-attached: hosting may still be provisioning")
    end)

    assert {:error, :no_cloud_attached} = Files.write(@drive, "x", "y", 1)
  end

  test "delete reports what was withdrawn and what a device still publishes" do
    Req.Test.stub(Salix.Drive.Files, fn conn ->
      assert conn.method == "DELETE"
      assert query(conn)["path"] == "old.txt"
      Req.Test.json(conn, %{"withdrawn" => true, "still_published" => true})
    end)

    assert {:ok, %{withdrawn: true, still_published: true}} = Files.delete(@drive, "old.txt")
  end

  test "status reads the browse and write halves" do
    Req.Test.stub(Salix.Drive.Files, fn conn ->
      assert conn.request_path == @base

      # The control plane's shape: attached readers under `devices`.
      Req.Test.json(conn, %{
        "enabled" => true,
        "devices" => [
          %{
            "device" => "cloud-1",
            "origin" => "cloud-1@default.comma-x.sync.test",
            "spaces" => ["comma-drive"]
          }
        ],
        "attach_url" => "https://sync.test/agent/v1/attach",
        "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
      })
    end)

    assert {:ok, %{browse_enabled: true, attached: true, writes: true}} = Files.status(@drive)
  end

  test "an attached daemon without the bound space does not make the Drive readable" do
    for spaces <- [[], ["other-space"]] do
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        Req.Test.json(conn, %{
          "enabled" => true,
          "devices" => [%{"device" => "cloud-1", "spaces" => spaces}],
          "writes" => %{"enabled" => true, "attached" => true, "device" => "cloud-1"}
        })
      end)

      assert {:ok, %{browse_enabled: true, attached: false, writes: true}} = Files.status(@drive)
    end
  end

  test "status with no attached device reads as not attached" do
    Req.Test.stub(Salix.Drive.Files, fn conn ->
      Req.Test.json(conn, %{
        "enabled" => true,
        "devices" => [],
        "writes" => %{"enabled" => true, "attached" => false, "device" => ""}
      })
    end)

    assert {:ok, %{browse_enabled: true, attached: false, writes: false}} = Files.status(@drive)
  end

  test "a transport failure is retryable" do
    Req.Test.stub(Salix.Drive.Files, fn conn ->
      Req.Test.transport_error(conn, :timeout)
    end)

    assert {:error, {:retryable, _}} = Files.list(@drive, "")
    assert {:error, {:retryable, _}} = Files.read(@drive, "a", 10)
  end

  describe "async streaming across processes" do
    setup do
      SystemsClock.reset()
      :ok
    end

    test "a stream opened in one process can be enumerated from a worker Task" do
      port =
        start_http_server(fn sock ->
          head = "HTTP/1.1 200 OK\r\ncontent-length: 10\r\nconnection: close\r\n\r\nhello"
          :ok = :gen_tcp.send(sock, head)

          :ok = :gen_tcp.send(sock, "world")
        end)

      assert {:ok, stream, 10} = Files.stream(http_drive(port), "meeting.m4a")

      worker =
        SystemsRuntime.Task.async(fn ->
          stream |> Enum.to_list() |> IO.iodata_to_binary()
        end)

      assert {:ok, "helloworld"} = SystemsClock.yield(worker, 5_000)
    end

    test "halting early or stalling in a worker Task cancels without killing opener" do
      port =
        start_http_server(fn sock ->
          head = "HTTP/1.1 200 OK\r\ncontent-length: 100\r\nconnection: close\r\n\r\nhello"
          :ok = :gen_tcp.send(sock, head)

          _ = :gen_tcp.recv(sock, 0, 5_000)
        end)

      assert {:ok, early_stream, 100} = Files.stream(http_drive(port), "early.m4a")

      early_worker =
        SystemsRuntime.Task.async(fn ->
          early_stream |> Enum.take(1) |> IO.iodata_to_binary()
        end)

      assert {:ok, "hello"} = SystemsClock.yield(early_worker, 5_000)

      assert {:ok, stalled_stream, 100} =
               Files.stream(http_drive(port, receive_timeout: 200), "stalled.m4a")

      stalled_worker =
        SystemsRuntime.Task.async(fn ->
          try do
            Enum.to_list(stalled_stream)
          rescue
            error -> {:rescued, Exception.message(error)}
          end
        end)

      assert {:ok, {:rescued, "synchronicity download stalled"}} =
               SystemsClock.yield(stalled_worker, 5_000)
    end

    test "async /browse/file response root mismatch cancels the stalled socket immediately and falls back to the next live leg" do
      dev_a = "dev-a@default.comma-x.sync.test"
      dev_b = "dev-b@default.comma-x.sync.test"
      test_pid = SystemsRuntime.Proc.self()

      port =
        start_http_server(fn sock, request ->
          req_line = request |> String.split("\r\n", parts: 2) |> hd()

          cond do
            String.contains?(req_line, "/browse/stat?") ->
              mtime = if String.contains?(req_line, "origin=dev-a"), do: @newer, else: @older
              origin = if String.contains?(req_line, "origin=dev-a"), do: dev_a, else: dev_b

              body =
                Jason.encode!(%{
                  "versions" => [
                    %{
                      "root" => "a-root",
                      "kind" => "file",
                      "size" => 6,
                      "mtime_ns" => mtime,
                      "attestors" => [origin]
                    }
                  ]
                })

              headers =
                "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n" <>
                  "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n"

              :ok = :gen_tcp.send(sock, headers <> body)

            String.contains?(req_line, "/browse/file?") and
                String.contains?(req_line, "origin=dev-a") ->
              head =
                "HTTP/1.1 200 OK\r\ncontent-length: 100\r\nx-synch-root: c-root\r\n\r\npart"

              :ok = :gen_tcp.send(sock, head)

              case :gen_tcp.recv(sock, 0, 5_000) do
                {:error, :closed} ->
                  SystemsRuntime.Proc.send(test_pid, {:dev_a_cancelled, :closed})

                other ->
                  SystemsRuntime.Proc.send(test_pid, {:dev_a_cancelled, other})
              end

            String.contains?(req_line, "/browse/file?") and
                String.contains?(req_line, "origin=dev-b") ->
              body = "from-b"

              headers =
                "HTTP/1.1 200 OK\r\ncontent-length: #{byte_size(body)}\r\n" <>
                  "x-synch-root: a-root\r\nconnection: close\r\n\r\n"

              :ok = :gen_tcp.send(sock, headers <> body)

            true ->
              body =
                Jason.encode!(%{
                  "enabled" => true,
                  "devices" => [
                    device("dev-a", ["comma-drive"]),
                    device("dev-b", ["comma-drive"])
                  ]
                })

              headers =
                "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n" <>
                  "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n"

              :ok = :gen_tcp.send(sock, headers <> body)
          end
        end)

      assert {:ok, "from-b", false} = Files.read(http_drive(port), "race.bin", 1024)

      cancelled =
        SystemsClock.vreceive do
          {:dev_a_cancelled, reason} -> reason
        after
          2_000 -> :timed_out
        end

      assert cancelled == :closed
    end
  end

  describe "walk truncation, view error propagation, concurrent multi-view merge, incremental dir_exists?, and Retry-After" do
    @cloud_origin "cloud-1@default.comma-x.sync.test"
    @dev1_origin "dev-1@default.comma-x.sync.test"
    @dev2_origin "dev-2@default.comma-x.sync.test"
    @dev3_origin "dev-3@default.comma-x.sync.test"

    test "walk_truncated?/1 flips true on 50-page cap and stalled cursor in single and multi views" do
      # 1) Single-view 50-page cap
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case conn.request_path do
          @base ->
            browse_status(conn, [device("cloud-1", ["comma-drive"])])

          @base <> "/ls" ->
            page =
              case query(conn)["cursor"] do
                nil -> 1
                "" -> 1
                "p" <> rest -> String.to_integer(rest)
              end

            Req.Test.json(conn, %{
              "entries" => [entry("f#{page}.txt", "file", page)],
              "cursor" => "p#{page + 1}"
            })
        end
      end)

      walk_opts = Files.new_walk_opts(@drive)
      refute Files.walk_truncated?(walk_opts)
      assert {:ok, entries} = Files.list(@drive, "", walk_opts)
      assert length(entries) == 50
      assert Files.walk_truncated?(walk_opts)

      # 2) Single-view complete walk stays false
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case conn.request_path do
          @base ->
            browse_status(conn, [device("cloud-1", ["comma-drive"])])

          @base <> "/ls" ->
            Req.Test.json(conn, %{"entries" => [entry("ok.txt", "file", 1)], "cursor" => ""})
        end
      end)

      clean_opts = Files.new_walk_opts(@drive)
      assert {:ok, [%{path: "ok.txt"}]} = Files.list(@drive, "", clean_opts)
      refute Files.walk_truncated?(clean_opts)

      # 3) Multi-view stalled cursor marks walk_truncated?
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case {conn.request_path, query(conn)["origin"]} do
          {@base, _} ->
            browse_status(conn, [
              device("cloud-1", ["comma-drive"]),
              device("dev-1", ["comma-drive"])
            ])

          {@base <> "/ls", @cloud_origin} ->
            Req.Test.json(conn, %{"entries" => [entry("cloud.txt", "file", 1)], "cursor" => ""})

          {@base <> "/ls", @dev1_origin} ->
            # Repeats the exact same cursor to trigger stall protection
            Req.Test.json(conn, %{
              "entries" => [entry("stuck.txt", "file", 1)],
              "cursor" => "same-cursor"
            })

          {@base <> "/stat", _} ->
            Req.Test.json(conn, %{"versions" => []})
        end
      end)

      multi_opts = Files.new_walk_opts(@drive)
      assert {:ok, multi_entries} = Files.list(@drive, "", multi_opts)
      assert Enum.any?(multi_entries, &(&1.path == "cloud.txt"))
      assert Files.walk_truncated?(multi_opts)
    end

    test "resolve_views propagates auth, disabled, 503, and timeout errors without calling /browse/ls, while 404 falls back to :single" do
      error_cases = [
        {401, %{"error" => %{"code" => "unauthorized"}}, :auth},
        {403, %{"error" => %{"code" => "forbidden"}}, :auth},
        {409, %{"error" => %{"code" => "browse-disabled"}}, :browse_disabled},
        {409, %{"error" => %{"code" => "hosting-disabled"}}, :hosting_disabled},
        {503, %{"error" => %{"code" => "no-cloud-attached"}}, :no_cloud_attached}
      ]

      for {status, body, expected} <- error_cases do
        ls_calls = :atomics.new(1, [])

        Req.Test.stub(Salix.Drive.Files, fn conn ->
          case conn.request_path do
            @base ->
              conn |> put_status(status) |> Req.Test.json(body)

            @base <> "/ls" ->
              :atomics.add(ls_calls, 1, 1)
              Req.Test.json(conn, %{"entries" => [], "cursor" => ""})
          end
        end)

        assert {:error, ^expected} = Files.list(@drive, "")
        assert :atomics.get(ls_calls, 1) == 0
      end

      # Transport timeout on /browse propagates rather than falling back to :single.
      ls_calls = :atomics.new(1, [])

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case conn.request_path do
          @base ->
            Req.Test.transport_error(conn, :timeout)

          @base <> "/ls" ->
            :atomics.add(ls_calls, 1, 1)
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})
        end
      end)

      assert {:error, {:retryable, {Req.TransportError, :timeout}}} = Files.list(@drive, "")
      assert :atomics.get(ls_calls, 1) == 0

      # 404 on /browse keeps backward-compatible :single fallback for older control planes.
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case conn.request_path do
          @base ->
            send_resp(conn, 404, "not found")

          @base <> "/ls" ->
            Req.Test.json(conn, %{"entries" => [entry("legacy.txt", "file", 3)], "cursor" => ""})
        end
      end)

      assert {:ok, [%{path: "legacy.txt"}]} = Files.list(@drive, "")
    end

    test "list_multi_views fans out concurrently across 4 views and merges deterministically regardless of completion order" do
      test_pid = SystemsRuntime.Proc.self()
      origins = [@cloud_origin, @dev1_origin, @dev2_origin, @dev3_origin]

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case conn.request_path do
          @base ->
            browse_status(conn, [
              device("cloud-1", ["comma-drive"]),
              device("dev-1", ["comma-drive"]),
              device("dev-2", ["comma-drive"]),
              device("dev-3", ["comma-drive"])
            ])

          @base <> "/ls" ->
            origin = query(conn)["origin"]
            worker = SystemsRuntime.Proc.self()
            SystemsRuntime.Proc.send(test_pid, {:ls_entered, origin, worker})

            receive do
              :release -> :ok
            end

            entries =
              case origin do
                @cloud_origin ->
                  [
                    entry("shared.txt", "file", 10)
                    |> Map.put("mtime_ns", 1_000)
                    |> Map.put("origin", @cloud_origin)
                    |> Map.put("root", "r-cloud"),
                    entry("only-cloud.txt", "file", 1)
                    |> Map.put("origin", @cloud_origin)
                  ]

                @dev1_origin ->
                  [
                    entry("shared.txt", "file", 20)
                    |> Map.put("mtime_ns", 3_000)
                    |> Map.put("origin", @dev1_origin)
                    |> Map.put("root", "r-dev1"),
                    entry("only-dev1.txt", "file", 2)
                    |> Map.put("origin", @dev1_origin)
                  ]

                @dev2_origin ->
                  [
                    entry("shared.txt", "file", 15)
                    |> Map.put("mtime_ns", 2_000)
                    |> Map.put("origin", @dev2_origin)
                    |> Map.put("root", "r-dev2"),
                    entry("only-dev2.txt", "file", 3)
                    |> Map.put("origin", @dev2_origin)
                  ]

                @dev3_origin ->
                  [
                    entry("only-dev3.txt", "file", 4)
                    |> Map.put("origin", @dev3_origin)
                  ]
              end

            Req.Test.json(conn, %{"entries" => entries, "cursor" => ""})
        end
      end)

      list_task =
        Task.async(fn ->
          Files.list(@drive, "")
        end)

      # Explicit barrier: all 4 origins MUST enter /browse/ls before any one is released.
      entered =
        for _ <- 1..4, into: %{} do
          receive do
            {:ls_entered, origin, worker} -> {origin, worker}
          end
        end

      assert MapSet.new(Map.keys(entered)) == MapSet.new(origins)

      # Release in reverse order (dev3 -> dev2 -> dev1 -> cloud) to verify merge determinism.
      for origin <- Enum.reverse(origins) do
        SystemsRuntime.Proc.send(Map.fetch!(entered, origin), :release)
      end

      assert {:ok, merged} = Task.await(list_task, :infinity)

      assert Enum.map(merged, & &1.path) == [
               "only-cloud.txt",
               "only-dev1.txt",
               "only-dev2.txt",
               "only-dev3.txt",
               "shared.txt"
             ]

      shared = Enum.find(merged, &(&1.path == "shared.txt"))
      assert shared.root == "r-dev1"
      assert shared.size == 20
      assert shared.mtime_ns == 3_000
    end

    test "incremental dir_exists? scales across 45 pages of tombstones and detects live entry on final page" do
      total_pages = 45
      per_page = 100

      stub_pages = fn live_on_last? ->
        Req.Test.stub(Salix.Drive.Files, fn conn ->
          case conn.request_path do
            @base ->
              browse_status(conn, [
                device("cloud-1", ["comma-drive"]),
                device("dev-1", ["comma-drive"])
              ])

            @base <> "/ls" ->
              origin = query(conn)["origin"]

              page =
                case query(conn)["cursor"] do
                  nil -> 1
                  "" -> 1
                  "p" <> rest -> String.to_integer(rest)
                end

              entries =
                for i <- 1..per_page do
                  idx = (page - 1) * per_page + i
                  name = "big/item_#{String.pad_leading(Integer.to_string(idx), 5, "0")}.txt"

                  if live_on_last? and page == total_pages and i == per_page and
                       origin == @dev1_origin do
                    entry(name, "file", 42)
                    |> Map.put("mtime_ns", 2_000_000_000)
                    |> Map.put("origin", origin)
                    |> Map.put("root", "live-final")
                  else
                    entry(name, "tombstone", 0)
                    |> Map.put("mtime_ns", 1_000_000_000)
                    |> Map.put("origin", origin)
                    |> Map.put("root", "tomb-#{idx}")
                  end
                end

              next_cursor = if page < total_pages, do: "p#{page + 1}", else: ""
              Req.Test.json(conn, %{"entries" => entries, "cursor" => next_cursor})
          end
        end)
      end

      stub_pages.(true)
      assert {:ok, true} = Files.dir_exists?(@drive, "big")

      stub_pages.(false)
      assert {:ok, false} = Files.dir_exists?(@drive, "big")
    end

    test "request retries honor Retry-After on 429/503 within walk budget and fail fast when Retry-After exceeds remaining budget" do
      # 1) 429 with retry-after: 2 sleeps exact 2_000ms virtual time and succeeds on attempt 2.
      attempts = :atomics.new(1, [])

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case conn.request_path do
          @base ->
            browse_status(conn, [device("cloud-1", ["comma-drive"])])

          @base <> "/ls" ->
            case :atomics.add_get(attempts, 1, 1) do
              1 ->
                conn
                |> put_resp_header("retry-after", "2")
                |> send_resp(429, "rate-limited")

              2 ->
                Req.Test.json(conn, %{"entries" => [entry("ok.txt", "file", 1)], "cursor" => ""})
            end
        end
      end)

      t0 = SystemsClock.monotonic_time(:millisecond)
      opts = Files.new_walk_opts(@drive, walk_timeout: 10_000)
      assert {:ok, [%{path: "ok.txt"}]} = Files.list(@drive, "", opts)
      assert :atomics.get(attempts, 1) == 2
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 2_000

      # 2) 503 with retry-after: 0 retries immediately without advancing virtual clock.
      :atomics.put(attempts, 1, 0)

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case conn.request_path do
          @base ->
            browse_status(conn, [device("cloud-1", ["comma-drive"])])

          @base <> "/ls" ->
            case :atomics.add_get(attempts, 1, 1) do
              1 ->
                conn
                |> put_resp_header("retry-after", "0")
                |> send_resp(503, "busy")

              2 ->
                Req.Test.json(conn, %{"entries" => [entry("fast.txt", "file", 1)], "cursor" => ""})
            end
        end
      end)

      t0 = SystemsClock.monotonic_time(:millisecond)
      opts = Files.new_walk_opts(@drive, walk_timeout: 10_000)
      assert {:ok, [%{path: "fast.txt"}]} = Files.list(@drive, "", opts)
      assert :atomics.get(attempts, 1) == 2
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 0

      # 3) 429 with retry-after: 30 exceeds remaining walk_timeout (5_000ms) -> fails immediately after 1 attempt.
      :atomics.put(attempts, 1, 0)

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case conn.request_path do
          @base ->
            browse_status(conn, [device("cloud-1", ["comma-drive"])])

          @base <> "/ls" ->
            :atomics.add(attempts, 1, 1)

            conn
            |> put_resp_header("retry-after", "30")
            |> send_resp(429, "rate-limited")
        end
      end)

      t0 = SystemsClock.monotonic_time(:millisecond)
      opts = Files.new_walk_opts(@drive, walk_timeout: 5_000)
      assert {:error, {:retryable, {:status, 429}}} = Files.list(@drive, "", opts)
      assert :atomics.get(attempts, 1) == 1
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 0

      # 4) Oversized all-digit retry-after (>10 significant digits) is treated as over-budget
      #    and fails fast without sleeping or retrying; non-digit (HTTP-date) falls back to 150ms.
      :atomics.put(attempts, 1, 0)

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case conn.request_path do
          @base ->
            browse_status(conn, [device("cloud-1", ["comma-drive"])])

          @base <> "/ls" ->
            :atomics.add(attempts, 1, 1)

            conn
            |> put_resp_header("retry-after", String.duplicate("9", 25))
            |> send_resp(429, "rate-limited")
        end
      end)

      t0 = SystemsClock.monotonic_time(:millisecond)
      opts = Files.new_walk_opts(@drive, walk_timeout: 10_000)
      assert {:error, {:retryable, {:status, 429}}} = Files.list(@drive, "", opts)
      assert :atomics.get(attempts, 1) == 1
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 0

      :atomics.put(attempts, 1, 0)

      Req.Test.stub(Salix.Drive.Files, fn conn ->
        case conn.request_path do
          @base ->
            browse_status(conn, [device("cloud-1", ["comma-drive"])])

          @base <> "/ls" ->
            case :atomics.add_get(attempts, 1, 1) do
              1 ->
                conn
                |> put_resp_header("retry-after", "Wed, 21 Oct 2026 07:28:00 GMT")
                |> send_resp(429, "rate-limited")

              2 ->
                Req.Test.json(conn, %{
                  "entries" => [entry("fallback.txt", "file", 1)],
                  "cursor" => ""
                })
            end
        end
      end)

      t0 = SystemsClock.monotonic_time(:millisecond)
      opts = Files.new_walk_opts(@drive, walk_timeout: 10_000)
      assert {:ok, [%{path: "fallback.txt"}]} = Files.list(@drive, "", opts)
      assert :atomics.get(attempts, 1) == 2
      assert SystemsClock.monotonic_time(:millisecond) - t0 == 150
    end

    test "dir_exists? matches list on page-2 view failure (503/404)" do
      offline_origin = "offline-laptop@default.comma-x.sync.test"

      for page2_status <- [503, 404] do
        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]
          cursor = query(conn)["cursor"]

          case {conn.request_path, origin, cursor} do
            {@base, _, _} ->
              browse_status(conn, [
                device("dev-1", ["comma-drive"]),
                device("cloud-1", ["comma-drive"])
              ])

            # View A (dev-1): page 1 has newer tombstone for offline_origin on dir/x.txt + cursor p2.
            {@base <> "/ls", @dev1_origin, nil} ->
              tomb = %{
                "name" => "x.txt",
                "path" => "dir/x.txt",
                "kind" => "tombstone",
                "size" => 0,
                "mtime_ns" => 2_000,
                "versions" => 1,
                "origin" => offline_origin,
                "root" => "tomb-2",
                "all" => [
                  %{
                    "root" => "tomb-2",
                    "kind" => "tombstone",
                    "size" => 0,
                    "mtime_ns" => 2_000,
                    "seq" => 2,
                    "attestors" => [offline_origin]
                  }
                ]
              }

              Req.Test.json(conn, %{"entries" => [tomb], "cursor" => "p2"})

            # View A page 2 fails with 503 or 404.
            {@base <> "/ls", @dev1_origin, "p2"} ->
              send_resp(conn, page2_status, "page2 failed")

            {@base <> "/stat", @dev1_origin, _} ->
              send_resp(conn, page2_status, "stat failed")

            # View B (cloud-1): single page has older live file dir/x.txt from offline_origin.
            {@base <> "/ls", @cloud_origin, _} ->
              live = %{
                "name" => "x.txt",
                "path" => "dir/x.txt",
                "kind" => "file",
                "size" => 12,
                "mtime_ns" => 1_000,
                "versions" => 1,
                "origin" => offline_origin,
                "root" => "live-1",
                "all" => [
                  %{
                    "root" => "live-1",
                    "kind" => "file",
                    "size" => 12,
                    "mtime_ns" => 1_000,
                    "seq" => 1,
                    "attestors" => [offline_origin]
                  }
                ]
              }

              Req.Test.json(conn, %{"entries" => [live], "cursor" => ""})

            {@base <> "/stat", @cloud_origin, _} ->
              Req.Test.json(conn, %{
                "versions" => [
                  %{
                    "root" => "live-1",
                    "kind" => "file",
                    "size" => 12,
                    "mtime_ns" => 1_000,
                    "seq" => 1,
                    "origin" => offline_origin,
                    "attestors" => [offline_origin]
                  }
                ]
              })
          end
        end)

        assert {:ok, [%{path: "dir/x.txt", kind: "file"}]} = Files.list(@drive, "dir")
        assert {:ok, true} = Files.dir_exists?(@drive, "dir")
      end
    end

    test "dir_exists? matches list on cross-page tombstone-to-live overwrite" do
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        origin = query(conn)["origin"]
        cursor = query(conn)["cursor"]

        case {conn.request_path, origin, cursor} do
          {@base, _, _} ->
            browse_status(conn, [
              device("dev-1", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ])

          {@base <> "/ls", @dev1_origin, nil} ->
            tomb =
              entry("dir/a.txt", "tombstone", 0)
              |> Map.put("mtime_ns", 1_000)
              |> Map.put("origin", @dev1_origin)
              |> Map.put("root", "tomb-a")

            Req.Test.json(conn, %{"entries" => [tomb], "cursor" => "p2"})

          {@base <> "/ls", @dev1_origin, "p2"} ->
            live =
              entry("dir/a.txt", "file", 99)
              |> Map.put("mtime_ns", 2_000)
              |> Map.put("origin", @dev1_origin)
              |> Map.put("root", "live-a")

            Req.Test.json(conn, %{"entries" => [live], "cursor" => ""})

          {@base <> "/ls", @cloud_origin, _} ->
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})
        end
      end)

      assert {:ok, [%{path: "dir/a.txt", kind: "file"}]} = Files.list(@drive, "dir")
      assert {:ok, true} = Files.dir_exists?(@drive, "dir")
    end

    test "dir_exists? matches list when page 1 live is tombstoned on page 2" do
      Req.Test.stub(Salix.Drive.Files, fn conn ->
        origin = query(conn)["origin"]
        cursor = query(conn)["cursor"]

        case {conn.request_path, origin, cursor} do
          {@base, _, _} ->
            browse_status(conn, [
              device("dev-1", ["comma-drive"]),
              device("cloud-1", ["comma-drive"])
            ])

          {@base <> "/ls", @dev1_origin, nil} ->
            live =
              entry("dir/x.txt", "file", 10)
              |> Map.put("mtime_ns", 1_000)
              |> Map.put("origin", @dev1_origin)
              |> Map.put("root", "live-1")

            Req.Test.json(conn, %{"entries" => [live], "cursor" => "p2"})

          {@base <> "/ls", @dev1_origin, "p2"} ->
            tomb =
              entry("dir/x.txt", "tombstone", 0)
              |> Map.put("mtime_ns", 2_000)
              |> Map.put("origin", @dev1_origin)
              |> Map.put("root", "tomb-2")

            Req.Test.json(conn, %{"entries" => [tomb], "cursor" => ""})

          {@base <> "/ls", @cloud_origin, _} ->
            Req.Test.json(conn, %{"entries" => [], "cursor" => ""})
        end
      end)

      assert {:ok, [%{path: "dir/x.txt", kind: "tombstone"}]} = Files.list(@drive, "dir")
      assert {:ok, false} = Files.dir_exists?(@drive, "dir")
    end

    test "dir_exists? matches list when page 1 live fails on page 2 and peer is empty" do
      for page2_status <- [503, 404] do
        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]
          cursor = query(conn)["cursor"]

          case {conn.request_path, origin, cursor} do
            {@base, _, _} ->
              browse_status(conn, [
                device("dev-1", ["comma-drive"]),
                device("cloud-1", ["comma-drive"])
              ])

            {@base <> "/ls", @dev1_origin, nil} ->
              live =
                entry("dir/x.txt", "file", 10)
                |> Map.put("mtime_ns", 1_000)
                |> Map.put("origin", @dev1_origin)
                |> Map.put("root", "live-1")

              Req.Test.json(conn, %{"entries" => [live], "cursor" => "p2"})

            {@base <> "/ls", @dev1_origin, "p2"} ->
              send_resp(conn, page2_status, "failed")

            {@base <> "/ls", @cloud_origin, _} ->
              Req.Test.json(conn, %{"entries" => [], "cursor" => ""})
          end
        end)

        if page2_status == 503 do
          assert {:error, {:retryable, {:status, 503}}} = Files.list(@drive, "dir")
          assert {:error, {:retryable, {:status, 503}}} = Files.dir_exists?(@drive, "dir")
        else
          assert {:ok, []} = Files.list(@drive, "dir")
          assert {:ok, false} = Files.dir_exists?(@drive, "dir")
        end
      end
    end

    test "list_multi_views marks walk_truncated? when any view fails with a non-:not_found error while another succeeds" do
      for {status, body} <- [
            {503, "temporarily unavailable"},
            {503, Jason.encode!(%{"error" => %{"code" => "no-device-attached"}})}
          ] do
        Req.Test.stub(Salix.Drive.Files, fn conn ->
          origin = query(conn)["origin"]

          case {conn.request_path, origin} do
            {@base, _} ->
              browse_status(conn, [
                device("dev-1", ["comma-drive"]),
                device("cloud-1", ["comma-drive"])
              ])

            {@base <> "/ls", @dev1_origin} ->
              conn
              |> put_resp_content_type("application/json")
              |> send_resp(status, body)

            {@base <> "/ls", @cloud_origin} ->
              Req.Test.json(conn, %{
                "entries" => [entry("cloud.txt", "file", 4)],
                "cursor" => ""
              })
          end
        end)

        opts = Files.new_walk_opts(@drive)
        refute Files.walk_truncated?(opts)
        assert {:ok, [%{path: "cloud.txt"}]} = Files.list(@drive, "", opts)
        assert Files.walk_truncated?(opts)
      end
    end
  end

  defp start_http_server(file_handler) do
    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listen)

    SystemsRuntime.Proc.spawn(fn ->
      accept_loop(listen, file_handler)
    end)

    on_exit(fn ->
      :gen_tcp.close(listen)
    end)

    port
  end

  defp accept_loop(listen, file_handler) do
    case :gen_tcp.accept(listen, 5_000) do
      {:ok, sock} ->
        SystemsRuntime.Proc.spawn(fn ->
          handle_http_socket(sock, file_handler)
        end)

        accept_loop(listen, file_handler)

      {:error, _} ->
        :ok
    end
  end

  defp handle_http_socket(sock, file_handler) do
    try do
      request = read_http_headers(sock, "")

      cond do
        is_function(file_handler, 2) ->
          file_handler.(sock, request)

        String.contains?(request, "/browse/file?") ->
          file_handler.(sock)

        true ->
          body =
            Jason.encode!(%{
              "enabled" => true,
              "devices" => [],
              "writes" => %{"enabled" => false, "attached" => false, "device" => ""}
            })

          headers =
            "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n" <>
              "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n"

          :ok = :gen_tcp.send(sock, headers <> body)
      end
    after
      :gen_tcp.close(sock)
    end
  end

  defp read_http_headers(sock, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      acc
    else
      case :gen_tcp.recv(sock, 0, 5_000) do
        {:ok, data} -> read_http_headers(sock, acc <> data)
        {:error, _} -> acc
      end
    end
  end

  defp http_drive(port, req_options \\ []) do
    %Handle{
      group_id: "grp_1",
      base_url: "http://127.0.0.1:#{port}",
      org_slug: "comma-x",
      network: "default",
      space: "comma-drive",
      token: "synch_token",
      req_options: req_options
    }
  end
end
