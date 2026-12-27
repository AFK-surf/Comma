defmodule Comma.WhiteboardsTest do
  use ExUnit.Case, async: false

  alias Comma.Whiteboards

  defmodule FakeSalixVfs do
    use Agent

    def start_link(_opts \\ []) do
      Agent.start_link(
        fn ->
          %{
            files: %{},
            list_not_found?: false,
            read_paths: [],
            list_calls: 0,
            write_calls: [],
            next_write_hook: nil
          }
        end,
        name: __MODULE__
      )
    end

    def stop do
      case Process.whereis(__MODULE__) do
        pid when is_pid(pid) -> Agent.stop(pid)
        nil -> :ok
      end
    end

    def set_list_not_found(flag) do
      Agent.update(__MODULE__, &%{&1 | list_not_found?: flag})
    end

    def reset_counters do
      Agent.update(__MODULE__, &%{&1 | read_paths: [], list_calls: 0, write_calls: []})
    end

    def read_paths, do: Agent.get(__MODULE__, &Enum.reverse(&1.read_paths))
    def list_calls, do: Agent.get(__MODULE__, & &1.list_calls)
    def write_calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.write_calls))

    def put_raw_file(path, bytes) do
      Agent.update(__MODULE__, &%{&1 | files: Map.put(&1.files, path, bytes)})
    end

    def get_raw_file(path) do
      Agent.get(__MODULE__, &Map.get(&1.files, path))
    end

    def set_next_write_hook(fun) do
      Agent.update(__MODULE__, &%{&1 | next_write_hook: fun})
    end

    def list_agent_files(_workspace, dir, opts) do
      limit = Keyword.get(opts, :limit, 100)

      Agent.get_and_update(__MODULE__, fn state ->
        next_state = %{state | list_calls: state.list_calls + 1}

        result =
          if state.list_not_found? do
            {:error, :not_found}
          else
            files =
              state.files
              |> Enum.filter(fn {path, _bytes} -> String.starts_with?(path, dir) end)
              |> Enum.sort_by(&elem(&1, 0))
              |> Enum.take(limit)
              |> Enum.map(fn {path, bytes} ->
                %{
                  "path" => path,
                  "size" => byte_size(bytes),
                  "hash" => Whiteboards.revision_for(bytes)
                }
              end)

            {:ok, %{"files" => files, "next_cursor" => nil}}
          end

        {result, next_state}
      end)
    end

    def read_agent_file(_workspace, path, max_bytes) do
      Agent.get_and_update(__MODULE__, fn state ->
        next_state = %{state | read_paths: [path | state.read_paths]}

        result =
          case Map.fetch(state.files, path) do
            {:ok, bytes} when byte_size(bytes) <= max_bytes -> {:ok, bytes}
            {:ok, _bytes} -> {:error, :too_large}
            :error -> {:error, :not_found}
          end

        {result, next_state}
      end)
    end

    def write_agent_file(_workspace, path, bytes) do
      Agent.update(__MODULE__, fn state ->
        %{state | files: Map.put(state.files, path, bytes)}
      end)

      {:ok, %{"path" => path, "size" => byte_size(bytes)}}
    end

    def write_agent_file_conditional(_workspace, path, bytes, opts) do
      if_match = Keyword.get(opts, :if_match)

      Agent.get_and_update(__MODULE__, fn state ->
        state = %{state | write_calls: [{path, if_match} | state.write_calls]}

        {hook_result, state} =
          case state.next_write_hook do
            fun when is_function(fun, 3) ->
              fun.(state, path, if_match)

            nil ->
              {:proceed, state}
          end

        case hook_result do
          {:reply, reply} ->
            {reply, state}

          :proceed ->
            current = Map.get(state.files, path)

            case if_match do
              "none" ->
                if is_nil(current) do
                  next_files = Map.put(state.files, path, bytes)

                  {{:ok, %{"path" => path, "size" => byte_size(bytes)}},
                   %{state | files: next_files}}
                else
                  {{:error, :conflict}, state}
                end

              "*" ->
                next_files = Map.put(state.files, path, bytes)

                {{:ok, %{"path" => path, "size" => byte_size(bytes)}},
                 %{state | files: next_files}}

              expected when is_binary(expected) and expected != "" ->
                if is_binary(current) and Whiteboards.revision_for(current) == expected do
                  next_files = Map.put(state.files, path, bytes)

                  {{:ok, %{"path" => path, "size" => byte_size(bytes)}},
                   %{state | files: next_files}}
                else
                  {{:error, :conflict}, state}
                end

              _ ->
                {{:error, :precondition_required}, state}
            end
        end
      end)
    end

    def delete_agent_file(_workspace, path, _opts) do
      Agent.get_and_update(__MODULE__, fn state ->
        if Map.has_key?(state.files, path) do
          {{:ok, %{"deleted" => true}}, %{state | files: Map.delete(state.files, path)}}
        else
          {{:error, :not_found}, state}
        end
      end)
    end
  end

  setup do
    start_supervised!(FakeSalixVfs)
    prev_client = SystemsRuntime.get_env(:comma_core, :salix_client)
    SystemsRuntime.put_env(:comma_core, :salix_client, FakeSalixVfs)

    on_exit(fn ->
      if prev_client do
        SystemsRuntime.put_env(:comma_core, :salix_client, prev_client)
      else
        SystemsRuntime.delete_env(:comma_core, :salix_client)
      end
    end)

    %{scope: %{"id" => "ws_1", "default_group_id" => "grp_1", "router_agent_id" => "agt_1"}}
  end

  defp valid_upload_path(name \\ "cloak.png"),
    do: "/uploads/ABCDEFGHIJKLMNOPQRSTUV-#{name}"

  defp sample_board(id, overrides \\ %{}) do
    Map.merge(
      %{
        "schema_version" => 1,
        "id" => id,
        "title" => "白板",
        "conversation_id" => "cnv1_abc",
        "created_at_ms" => 1_798_218_202_000,
        "updated_at_ms" => 1_798_218_202_000,
        "camera" => %{"x" => 0.0, "y" => 0.0, "zoom" => 1.0},
        "nodes" => [
          %{
            "id" => "n_01",
            "kind" => "image",
            "title" => "斗篷外套",
            "x" => 120.0,
            "y" => 80.0,
            "w" => 420.0,
            "h" => 420.0,
            "natural_w" => 2048,
            "natural_h" => 2048,
            "z_index" => 1,
            "locked" => false,
            "asset" => %{"file_path" => valid_upload_path(), "mime_type" => "image/png"},
            "crop" => %{"u0" => 0.0, "v0" => 0.0, "u1" => 1.0, "v1" => 1.0},
            "pending_task" => nil,
            "updated_at_ms" => 1_798_218_202_000
          }
        ]
      },
      overrides
    )
  end

  test "list returns empty list when /whiteboards directory is absent or empty", %{scope: scope} do
    assert {:ok, %{"whiteboards" => [], "next_cursor" => nil}} = Whiteboards.list(scope)

    FakeSalixVfs.set_list_not_found(true)
    assert {:ok, %{"whiteboards" => [], "next_cursor" => nil}} = Whiteboards.list(scope)
  end

  test "put, get, list sorting, and idempotent delete round-trip with 64-char hex revision and _index.json",
       %{scope: scope} do
    board_a = sample_board("wb_board_a", %{"title" => "Older", "updated_at_ms" => 1000})
    board_b = sample_board("wb_board_b", %{"title" => "Newer", "updated_at_ms" => 2000})

    assert {:ok, %{"board" => ^board_a, "revision" => rev_a}} =
             Whiteboards.put(scope, "wb_board_a", board_a, if_match: "none")

    assert rev_a =~ ~r/\A[0-9a-f]{64}\z/

    assert {:ok, %{"board" => ^board_b, "revision" => rev_b}} =
             Whiteboards.put(scope, "wb_board_b", board_b, if_match: "none")

    assert rev_b =~ ~r/\A[0-9a-f]{64}\z/

    assert {:ok, %{"board" => ^board_a, "revision" => ^rev_a}} =
             Whiteboards.get(scope, "wb_board_a")

    # Listing reads ONLY /whiteboards/_index.json (1 VFS read, 0 list_agent_files calls)
    FakeSalixVfs.reset_counters()

    assert {:ok, %{"whiteboards" => [first, second], "next_cursor" => nil}} =
             Whiteboards.list(scope)

    assert FakeSalixVfs.read_paths() == ["/whiteboards/_index.json"]
    assert FakeSalixVfs.list_calls() == 0

    assert first["id"] == "wb_board_b"
    assert first["title"] == "Newer"
    assert first["node_count"] == 1
    assert first["revision"] == rev_b
    assert second["id"] == "wb_board_a"
    assert second["revision"] == rev_a

    # Delete removes board from VFS and from _index.json
    assert {:ok, %{"deleted" => true}} = Whiteboards.delete(scope, "wb_board_a")
    assert {:error, :not_found} = Whiteboards.get(scope, "wb_board_a")
    assert {:ok, %{"deleted" => true}} = Whiteboards.delete(scope, "wb_board_a")

    FakeSalixVfs.reset_counters()

    assert {:ok, %{"whiteboards" => [%{"id" => "wb_board_b"}], "next_cursor" => nil}} =
             Whiteboards.list(scope)

    assert FakeSalixVfs.read_paths() == ["/whiteboards/_index.json"]
  end

  test "missing If-Match returns :precondition_required and atomic CAS enforces If-Match without overwriting",
       %{scope: scope} do
    board_v1 = sample_board("wb_cas_01", %{"title" => "V1"})

    # Missing If-Match -> :precondition_required (HTTP 428)
    assert {:error, :precondition_required} = Whiteboards.put(scope, "wb_cas_01", board_v1)

    assert {:error, :precondition_required} =
             Whiteboards.put(scope, "wb_cas_01", board_v1, if_match: "   ")

    # If-Match: "none" creates once, second create conflicts with 64-hex revision
    assert {:ok, %{"revision" => rev1}} =
             Whiteboards.put(scope, "wb_cas_01", board_v1, if_match: "none")

    assert rev1 =~ ~r/\A[0-9a-f]{64}\z/

    assert {:error, {:revision_conflict, ^rev1, ^board_v1}} =
             Whiteboards.put(scope, "wb_cas_01", board_v1, if_match: "none")

    # Wrong revision conflicts and never overwrites
    board_v2 = sample_board("wb_cas_01", %{"title" => "V2"})
    wrong_hash = String.duplicate("0", 64)

    assert {:error, {:revision_conflict, ^rev1, ^board_v1}} =
             Whiteboards.put(scope, "wb_cas_01", board_v2, if_match: ~s("#{wrong_hash}"))

    # Simulate concurrent writer racing between read and atomic CAS write:
    # another writer commits board_concurrent right when atomic CAS runs,
    # triggering hash_mismatch -> :conflict and preserving board_concurrent.
    board_concurrent = sample_board("wb_cas_01", %{"title" => "Concurrent Winner"})
    concurrent_bytes = Jason.encode!(board_concurrent)
    concurrent_rev = Whiteboards.revision_for(concurrent_bytes)

    FakeSalixVfs.set_next_write_hook(fn state, path, _if_match ->
      if path == Whiteboards.board_path("wb_cas_01") do
        next_files = Map.put(state.files, path, concurrent_bytes)
        {:proceed, %{state | files: next_files, next_write_hook: nil}}
      else
        {:proceed, state}
      end
    end)

    assert {:error, {:revision_conflict, ^concurrent_rev, ^board_concurrent}} =
             Whiteboards.put(scope, "wb_cas_01", board_v2, if_match: ~s("#{rev1}"))

    assert {:ok, %{"board" => ^board_concurrent, "revision" => ^concurrent_rev}} =
             Whiteboards.get(scope, "wb_cas_01")

    # Matching quoted revision succeeds
    assert {:ok, %{"revision" => rev2}} =
             Whiteboards.put(scope, "wb_cas_01", board_v2, if_match: ~s("#{concurrent_rev}"))

    assert rev2 != concurrent_rev

    # Wildcard "*" overwrites unconditionally
    board_v3 = sample_board("wb_cas_01", %{"title" => "V3"})

    assert {:ok, %{"revision" => _rev3}} =
             Whiteboards.put(scope, "wb_cas_01", board_v3, if_match: "*")

    # Specific revision against missing/deleted board conflicts with revision "none", board nil
    assert {:error, {:revision_conflict, "none", nil}} =
             Whiteboards.put(scope, "wb_missing", sample_board("wb_missing"), if_match: rev1)
  end

  test "list paginates > 100 boards via limit and cursor in 1 VFS read per page", %{scope: scope} do
    boards_map =
      for i <- 1..125, into: %{} do
        id = "wb_page_" <> String.pad_leading(Integer.to_string(i), 3, "0")

        {id,
         %{
           "id" => id,
           "title" => "Board #{i}",
           "conversation_id" => "cnv1_page",
           "node_count" => rem(i, 5),
           "updated_at_ms" => 1_700_000_000_000 + i,
           "revision" => String.duplicate("a", 64)
         }}
      end

    FakeSalixVfs.put_raw_file(
      Whiteboards.index_path(),
      Jason.encode!(%{"schema_version" => 1, "boards" => boards_map})
    )

    FakeSalixVfs.reset_counters()

    # Walk all pages with limit 40 -> 40 + 40 + 40 + 5 = 125
    assert {:ok, %{"whiteboards" => p1, "next_cursor" => c1}} =
             Whiteboards.list(scope, limit: 40)

    assert length(p1) == 40
    assert is_binary(c1)

    assert {:ok, %{"whiteboards" => p2, "next_cursor" => c2}} =
             Whiteboards.list(scope, limit: 40, cursor: c1)

    assert length(p2) == 40
    assert is_binary(c2)

    assert {:ok, %{"whiteboards" => p3, "next_cursor" => c3}} =
             Whiteboards.list(scope, limit: 40, cursor: c2)

    assert length(p3) == 40
    assert is_binary(c3)

    assert {:ok, %{"whiteboards" => p4, "next_cursor" => nil}} =
             Whiteboards.list(scope, limit: 40, cursor: c3)

    assert length(p4) == 5

    all_ids = Enum.map(p1 ++ p2 ++ p3 ++ p4, & &1["id"])
    assert length(all_ids) == 125
    assert length(Enum.uniq(all_ids)) == 125
    assert hd(all_ids) == "wb_page_125"
    assert List.last(all_ids) == "wb_page_001"

    # Exactly 1 VFS read per page (4 total), zero list_agent_files calls
    assert FakeSalixVfs.read_paths() == List.duplicate("/whiteboards/_index.json", 4)
    assert FakeSalixVfs.list_calls() == 0

    # Limit > 100 is clamped to 100
    assert {:ok, %{"whiteboards" => clamped, "next_cursor" => clamped_cursor}} =
             Whiteboards.list(scope, limit: 500)

    assert length(clamped) == 100
    assert is_binary(clamped_cursor)

    # Malformed cursor returns bad_request
    assert {:error, {:bad_request, _}} = Whiteboards.list(scope, cursor: "not-a-valid-cursor")
  end

  test "list lazily bootstraps _index.json once from legacy .cboard.json files when index is absent",
       %{scope: scope} do
    legacy_board = sample_board("wb_legacy_01", %{"title" => "Legacy", "updated_at_ms" => 5000})
    legacy_bytes = Jason.encode!(legacy_board)
    FakeSalixVfs.put_raw_file(Whiteboards.board_path("wb_legacy_01"), legacy_bytes)

    assert {:ok, %{"whiteboards" => [entry], "next_cursor" => nil}} = Whiteboards.list(scope)
    assert entry["id"] == "wb_legacy_01"
    assert entry["title"] == "Legacy"
    assert entry["revision"] == Whiteboards.revision_for(legacy_bytes)
    assert is_binary(FakeSalixVfs.get_raw_file(Whiteboards.index_path()))

    # Subsequent list reads ONLY _index.json (O(1))
    FakeSalixVfs.reset_counters()
    assert {:ok, %{"whiteboards" => [^entry], "next_cursor" => nil}} = Whiteboards.list(scope)
    assert FakeSalixVfs.read_paths() == ["/whiteboards/_index.json"]
    assert FakeSalixVfs.list_calls() == 0
  end

  test "put retries _index.json CAS on concurrent index update without losing other boards", %{
    scope: scope
  } do
    board_a = sample_board("wb_idx_a", %{"title" => "Board A", "updated_at_ms" => 1000})
    board_b = sample_board("wb_idx_b", %{"title" => "Board B", "updated_at_ms" => 2000})
    board_c = sample_board("wb_idx_c", %{"title" => "Board C", "updated_at_ms" => 3000})

    assert {:ok, _} = Whiteboards.put(scope, "wb_idx_a", board_a, if_match: "none")

    # On the first _index.json write during board_b's put, inject board_c into _index.json
    # so the first CAS fails with :conflict and retries cleanly, preserving A, B, and C.
    FakeSalixVfs.set_next_write_hook(fn state, path, _if_match ->
      if path == Whiteboards.index_path() do
        current = Jason.decode!(Map.fetch!(state.files, path))

        injected_boards =
          Map.put(current["boards"], "wb_idx_c", %{
            "id" => "wb_idx_c",
            "title" => board_c["title"],
            "conversation_id" => board_c["conversation_id"],
            "node_count" => 1,
            "updated_at_ms" => 3000,
            "revision" => String.duplicate("c", 64)
          })

        injected_bytes = Jason.encode!(%{"schema_version" => 1, "boards" => injected_boards})
        next_files = Map.put(state.files, path, injected_bytes)
        {:proceed, %{state | files: next_files, next_write_hook: nil}}
      else
        {:proceed, state}
      end
    end)

    assert {:ok, _} = Whiteboards.put(scope, "wb_idx_b", board_b, if_match: "none")

    assert {:ok, %{"whiteboards" => listed, "next_cursor" => nil}} = Whiteboards.list(scope)
    assert Enum.map(listed, & &1["id"]) == ["wb_idx_c", "wb_idx_b", "wb_idx_a"]
  end

  test "put and delete skip overwriting a corrupt _index.json instead of wiping existing entries",
       %{scope: scope} do
    corrupt_bytes = "{corrupt json"
    FakeSalixVfs.put_raw_file(Whiteboards.index_path(), corrupt_bytes)

    board_new = sample_board("wb_corrupt_test", %{"title" => "New Board"})

    assert {:ok, %{"board" => ^board_new}} =
             Whiteboards.put(scope, "wb_corrupt_test", board_new, if_match: "none")

    assert FakeSalixVfs.get_raw_file(Whiteboards.index_path()) == corrupt_bytes

    assert {:ok, %{"deleted" => true}} = Whiteboards.delete(scope, "wb_corrupt_test")
    assert FakeSalixVfs.get_raw_file(Whiteboards.index_path()) == corrupt_bytes

    # Valid JSON missing a boards map is also treated as corrupt and left untouched
    invalid_shape = Jason.encode!(%{"schema_version" => 1, "boards" => "not_a_map"})
    FakeSalixVfs.put_raw_file(Whiteboards.index_path(), invalid_shape)

    assert {:ok, _} = Whiteboards.put(scope, "wb_corrupt_test", board_new, if_match: "none")
    assert FakeSalixVfs.get_raw_file(Whiteboards.index_path()) == invalid_shape
  end

  test "schema validation rejects invalid board_id (including _-prefixed reserved names), schema_version, node count, crop, and upload path",
       %{scope: scope} do
    assert {:error, {:bad_request, _}} = Whiteboards.get(scope, "../bad")
    assert {:error, {:bad_request, _}} = Whiteboards.get(scope, "_index")

    assert {:error, {:bad_request, _}} =
             Whiteboards.put(scope, "_index", sample_board("_index"), if_match: "none")

    assert {:error, {:bad_request, _}} =
             Whiteboards.put(scope, "ab", sample_board("ab"), if_match: "none")

    assert {:error, {:bad_request, _}} =
             Whiteboards.put(
               scope,
               "wb_valid",
               sample_board("wb_valid", %{"schema_version" => 2}),
               if_match: "none"
             )

    assert {:error, {:bad_request, _}} =
             Whiteboards.put(scope, "wb_valid", sample_board("wb_other"), if_match: "none")

    # > 2000 nodes rejected
    too_many_nodes =
      for i <- 1..2001 do
        %{"id" => "n_#{i}", "x" => 0, "y" => 0, "w" => 10, "h" => 10}
      end

    assert {:error, {:bad_request, msg}} =
             Whiteboards.put(
               scope,
               "wb_valid",
               sample_board("wb_valid", %{"nodes" => too_many_nodes}),
               if_match: "none"
             )

    assert msg =~ "2000"

    # Invalid crop bounds (< 0.02 span, inverted, out of [0, 1])
    for bad_crop <- [
          %{"u0" => 0.5, "v0" => 0.0, "u1" => 0.51, "v1" => 1.0},
          %{"u0" => 0.6, "v0" => 0.0, "u1" => 0.4, "v1" => 1.0},
          %{"u0" => -0.1, "v0" => 0.0, "u1" => 1.0, "v1" => 1.0},
          %{"u0" => 0.0, "v0" => 0.0, "u1" => 1.1, "v1" => 1.0}
        ] do
      bad_board =
        sample_board("wb_valid", %{
          "nodes" => [%{"id" => "n_1", "crop" => bad_crop}]
        })

      assert {:error, {:bad_request, _}} =
               Whiteboards.put(scope, "wb_valid", bad_board, if_match: "none")
    end

    # Invalid upload path rejected
    for bad_path <- ["/etc/passwd", "/uploads/short-file.png", "/uploads/../escape.png"] do
      bad_board =
        sample_board("wb_valid", %{
          "nodes" => [%{"id" => "n_1", "asset" => %{"file_path" => bad_path}}]
        })

      assert {:error, {:bad_request, _}} =
               Whiteboards.put(scope, "wb_valid", bad_board, if_match: "none")
    end

    # Duplicate node.id rejected
    dup_board =
      sample_board("wb_valid", %{
        "nodes" => [%{"id" => "n_dup"}, %{"id" => "n_dup"}]
      })

    assert {:error, {:bad_request, dup_msg}} =
             Whiteboards.put(scope, "wb_valid", dup_board, if_match: "none")

    assert dup_msg =~ "duplicate"

    # Non-boolean node.locked rejected
    for bad_locked <- ["true", 1, %{}] do
      bad_board =
        sample_board("wb_valid", %{
          "nodes" => [%{"id" => "n_1", "locked" => bad_locked}]
        })

      assert {:error, {:bad_request, lock_msg}} =
               Whiteboards.put(scope, "wb_valid", bad_board, if_match: "none")

      assert lock_msg =~ "locked"
    end

    # Empty asset.file_path rejected when pending_task is nil, allowed when pending_task is active
    empty_non_pending =
      sample_board("wb_valid", %{
        "nodes" => [
          %{
            "id" => "n_empty_non_pending",
            "asset" => %{"file_path" => "", "mime_type" => "image/png"},
            "pending_task" => nil
          }
        ]
      })

    assert {:error, {:bad_request, _}} =
             Whiteboards.put(scope, "wb_valid", empty_non_pending, if_match: "none")

    empty_pending =
      sample_board("wb_pending_empty", %{
        "nodes" => [
          %{
            "id" => "n_empty_pending",
            "asset" => %{"file_path" => "", "mime_type" => "image/png"},
            "pending_task" => %{
              "task_id" => "tsk_1",
              "action" => "quick_edit",
              "status" => "running"
            }
          }
        ]
      })

    assert {:ok, %{"board" => _saved}} =
             Whiteboards.put(scope, "wb_pending_empty", empty_pending, if_match: "none")

    # parse_hlc accepts "legacy" and "merge" non-empty actors
    assert {:ok, {1_798_218_202_000, 0, "legacy"}} =
             Whiteboards.parse_hlc("1798218202000:0000:legacy")

    assert {:ok, {1_798_218_202_000, 3, "merge"}} =
             Whiteboards.parse_hlc("1798218202000:0003:merge")

    # Older tombstone does NOT kill node whose field_hlcs has a newer HLC,
    # while tombstone >= max(node.hlc, field_hlcs) drops the zombie node.
    now_ms = SystemsClock.system_time(:millisecond)
    t_old = now_ms - 10_000
    t_mid = now_ms - 5_000
    t_new = now_ms - 1_000

    hlc = fn ms, actor ->
      "#{ms |> Integer.to_string() |> String.pad_leading(13, "0")}:0000:#{actor}"
    end

    tombstone_board =
      sample_board("wb_tombstone_hlc", %{
        "nodes" => [
          %{
            "id" => "n_saved_by_field_hlc",
            "hlc" => hlc.(t_old, "legacy"),
            "field_hlcs" => %{"rect" => hlc.(t_new, "merge")},
            "asset" => %{"file_path" => valid_upload_path("kept.png")}
          },
          %{
            "id" => "n_killed_by_tombstone",
            "hlc" => hlc.(t_old, "legacy"),
            "field_hlcs" => %{"rect" => hlc.(t_old, "actor_a")},
            "asset" => %{"file_path" => valid_upload_path("dead.png")}
          }
        ],
        "tombstones" => %{
          "n_saved_by_field_hlc" => %{"hlc" => hlc.(t_mid, "actor_b"), "deleted_at_ms" => t_mid},
          "n_killed_by_tombstone" => %{"hlc" => hlc.(t_mid, "actor_b"), "deleted_at_ms" => t_mid}
        }
      })

    assert {:ok, %{"board" => saved_tomb}} =
             Whiteboards.put(scope, "wb_tombstone_hlc", tombstone_board, if_match: "none")

    assert Enum.map(saved_tomb["nodes"], & &1["id"]) == ["n_saved_by_field_hlc"]

    # Payload > 2 MiB rejected with :file_too_large
    huge_title = String.duplicate("a", 2 * 1024 * 1024 + 100)

    assert {:error, :file_too_large} =
             Whiteboards.put(
               scope,
               "wb_valid",
               sample_board("wb_valid", %{"title" => huge_title}),
               if_match: "none"
             )
  end

  test "validates node.video.poster_path and matches it in board_references_upload_path?", %{
    scope: scope
  } do
    poster_path = valid_upload_path("video-poster.png")
    video_path = valid_upload_path("clip.mp4")

    for bad_video <- [
          "not-an-object",
          %{"poster_path" => "../etc/passwd"},
          %{"poster_path" => "/uploads/short-poster.png"},
          %{"poster_path" => 123}
        ] do
      bad_board =
        sample_board("wb_bad_video", %{
          "nodes" => [
            %{
              "id" => "n_bad_video",
              "kind" => "video",
              "asset" => %{"file_path" => video_path, "mime_type" => "video/mp4"},
              "video" => bad_video
            }
          ]
        })

      assert {:error, {:bad_request, msg}} =
               Whiteboards.put(scope, "wb_bad_video", bad_board, if_match: "none")

      assert msg =~ "video"
    end

    valid_board =
      sample_board("wb_valid_video", %{
        "nodes" => [
          %{
            "id" => "n_video_1",
            "kind" => "video",
            "asset" => %{"file_path" => video_path, "mime_type" => "video/mp4"},
            "video" => %{"poster_path" => poster_path, "duration_ms" => 5_000}
          },
          %{
            "id" => "n_video_empty_poster",
            "kind" => "video",
            "asset" => %{"file_path" => video_path, "mime_type" => "video/mp4"},
            "video" => %{"poster_path" => ""}
          },
          %{
            "id" => "n_video_nil_poster",
            "kind" => "video",
            "asset" => %{"file_path" => video_path, "mime_type" => "video/mp4"},
            "video" => %{"poster_path" => nil}
          }
        ]
      })

    assert {:ok, %{"board" => saved}} =
             Whiteboards.put(scope, "wb_valid_video", valid_board, if_match: "none")

    assert Whiteboards.board_references_upload_path?(saved, poster_path)
    assert Whiteboards.board_references_upload_path?(saved, video_path)
    refute Whiteboards.board_references_upload_path?(saved, valid_upload_path("other.png"))
  end
end
