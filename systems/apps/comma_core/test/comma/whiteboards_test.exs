defmodule Comma.WhiteboardsTest do
  use ExUnit.Case, async: false

  alias Comma.Whiteboards

  defmodule FakeSalixVfs do
    use Agent

    def start_link do
      Agent.start_link(fn -> %{files: %{}, list_not_found?: false} end, name: __MODULE__)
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

    def list_agent_files(_workspace, dir, _opts) do
      Agent.get(__MODULE__, fn state ->
        if state.list_not_found? do
          {:error, :not_found}
        else
          files =
            state.files
            |> Enum.filter(fn {path, _bytes} -> String.starts_with?(path, dir) end)
            |> Enum.sort_by(&elem(&1, 0))
            |> Enum.map(fn {path, bytes} ->
              %{
                "path" => path,
                "size" => byte_size(bytes),
                "hash" => Whiteboards.revision_for(bytes)
              }
            end)

          {:ok, %{"files" => files, "next_cursor" => nil}}
        end
      end)
    end

    def read_agent_file(_workspace, path, max_bytes) do
      Agent.get(__MODULE__, fn state ->
        case Map.fetch(state.files, path) do
          {:ok, bytes} when byte_size(bytes) <= max_bytes -> {:ok, bytes}
          {:ok, _bytes} -> {:error, :too_large}
          :error -> {:error, :not_found}
        end
      end)
    end

    def write_agent_file(_workspace, path, bytes) do
      Agent.update(__MODULE__, fn state ->
        %{state | files: Map.put(state.files, path, bytes)}
      end)

      {:ok, %{"path" => path, "size" => byte_size(bytes)}}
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
    {:ok, _pid} = FakeSalixVfs.start_link()
    prev_client = SystemsRuntime.get_env(:comma_core, :salix_client)
    SystemsRuntime.put_env(:comma_core, :salix_client, FakeSalixVfs)

    on_exit(fn ->
      if prev_client do
        SystemsRuntime.put_env(:comma_core, :salix_client, prev_client)
      else
        SystemsRuntime.delete_env(:comma_core, :salix_client)
      end

      FakeSalixVfs.stop()
    end)

    %{scope: %{"id" => "ws_1", "default_group_id" => "grp_1", "router_agent_id" => "agt_1"}}
  end

  defp valid_upload_path(name \\ "cloak.png"),
    do: "/uploads/ABCDEFGHIJKLMNOPQRSTUV-#{name}"

  defp sample_board(id \\ "wb_01TESTBOARD", overrides \\ %{}) do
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
    assert {:ok, []} = Whiteboards.list(scope)

    FakeSalixVfs.set_list_not_found(true)
    assert {:ok, []} = Whiteboards.list(scope)
  end

  test "put, get, list sorting, and idempotent delete round-trip with 16-char hex revision", %{
    scope: scope
  } do
    board_a = sample_board("wb_board_a", %{"title" => "Older", "updated_at_ms" => 1000})
    board_b = sample_board("wb_board_b", %{"title" => "Newer", "updated_at_ms" => 2000})

    assert {:ok, %{"board" => ^board_a, "revision" => rev_a}} =
             Whiteboards.put(scope, "wb_board_a", board_a, if_match: "none")

    assert rev_a =~ ~r/\A[0-9a-f]{16}\z/

    assert {:ok, %{"board" => ^board_b, "revision" => rev_b}} =
             Whiteboards.put(scope, "wb_board_b", board_b)

    assert {:ok, %{"board" => ^board_a, "revision" => ^rev_a}} =
             Whiteboards.get(scope, "wb_board_a")

    assert {:ok, [first, second]} = Whiteboards.list(scope)
    assert first["id"] == "wb_board_b"
    assert first["title"] == "Newer"
    assert first["node_count"] == 1
    assert first["revision"] == rev_b
    assert second["id"] == "wb_board_a"
    assert second["revision"] == rev_a

    assert {:ok, %{"deleted" => true}} = Whiteboards.delete(scope, "wb_board_a")
    assert {:error, :not_found} = Whiteboards.get(scope, "wb_board_a")
    assert {:ok, %{"deleted" => true}} = Whiteboards.delete(scope, "wb_board_a")
  end

  test "ETag CAS enforces If-Match and returns revision_conflict with current board", %{
    scope: scope
  } do
    board_v1 = sample_board("wb_cas_01", %{"title" => "V1"})
    {:ok, %{"revision" => rev1}} = Whiteboards.put(scope, "wb_cas_01", board_v1)

    # Creating again with If-Match: "none" conflicts
    assert {:error, {:revision_conflict, ^rev1, ^board_v1}} =
             Whiteboards.put(scope, "wb_cas_01", board_v1, if_match: "none")

    # Wrong revision conflicts
    board_v2 = sample_board("wb_cas_01", %{"title" => "V2"})

    assert {:error, {:revision_conflict, ^rev1, ^board_v1}} =
             Whiteboards.put(scope, "wb_cas_01", board_v2, if_match: ~s("0000000000000000"))

    # Matching quoted revision succeeds
    assert {:ok, %{"revision" => rev2}} =
             Whiteboards.put(scope, "wb_cas_01", board_v2, if_match: ~s("#{rev1}"))

    assert rev2 != rev1

    # Wildcard "*" overwrites unconditionally
    board_v3 = sample_board("wb_cas_01", %{"title" => "V3"})

    assert {:ok, %{"revision" => _rev3}} =
             Whiteboards.put(scope, "wb_cas_01", board_v3, if_match: "*")

    # Specific revision against missing board conflicts with nil
    assert {:error, {:revision_conflict, nil, nil}} =
             Whiteboards.put(scope, "wb_missing", sample_board("wb_missing"), if_match: rev1)
  end

  test "schema validation rejects invalid board_id, schema_version, node count, crop, and upload path",
       %{scope: scope} do
    assert {:error, {:bad_request, _}} = Whiteboards.get(scope, "../bad")
    assert {:error, {:bad_request, _}} = Whiteboards.put(scope, "ab", sample_board("ab"))

    assert {:error, {:bad_request, _}} =
             Whiteboards.put(
               scope,
               "wb_valid",
               sample_board("wb_valid", %{"schema_version" => 2})
             )

    assert {:error, {:bad_request, _}} =
             Whiteboards.put(scope, "wb_valid", sample_board("wb_other"))

    # > 2000 nodes rejected
    too_many_nodes =
      for i <- 1..2001 do
        %{"id" => "n_#{i}", "x" => 0, "y" => 0, "w" => 10, "h" => 10}
      end

    assert {:error, {:bad_request, msg}} =
             Whiteboards.put(
               scope,
               "wb_valid",
               sample_board("wb_valid", %{"nodes" => too_many_nodes})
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

      assert {:error, {:bad_request, _}} = Whiteboards.put(scope, "wb_valid", bad_board)
    end

    # Invalid upload path rejected
    for bad_path <- ["/etc/passwd", "/uploads/short-file.png", "/uploads/../escape.png"] do
      bad_board =
        sample_board("wb_valid", %{
          "nodes" => [%{"id" => "n_1", "asset" => %{"file_path" => bad_path}}]
        })

      assert {:error, {:bad_request, _}} = Whiteboards.put(scope, "wb_valid", bad_board)
    end

    # Duplicate node.id rejected
    dup_board =
      sample_board("wb_valid", %{
        "nodes" => [%{"id" => "n_dup"}, %{"id" => "n_dup"}]
      })

    assert {:error, {:bad_request, dup_msg}} = Whiteboards.put(scope, "wb_valid", dup_board)
    assert dup_msg =~ "duplicate"

    # Non-boolean node.locked rejected
    for bad_locked <- ["true", 1, %{}] do
      bad_board =
        sample_board("wb_valid", %{
          "nodes" => [%{"id" => "n_1", "locked" => bad_locked}]
        })

      assert {:error, {:bad_request, lock_msg}} = Whiteboards.put(scope, "wb_valid", bad_board)
      assert lock_msg =~ "locked"
    end

    # Payload > 2 MiB rejected with :file_too_large
    huge_title = String.duplicate("a", 2 * 1024 * 1024 + 100)

    assert {:error, :file_too_large} =
             Whiteboards.put(
               scope,
               "wb_valid",
               sample_board("wb_valid", %{"title" => huge_title})
             )
  end
end
