defmodule SalixAgent.DriveMountTest do
  @moduledoc """
  The `/drive/...` mount of `SalixAgent.FileBackend` over a fake Drive port:
  routing, path validation, eager writes with no journal event, the bounded
  listing, and the unconfigured refusal.
  """
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle
  alias SalixAgent.{DriveMount, FileBackend, Tools}

  defmodule FakeDrive do
    @behaviour SalixAgent.Drive

    defp pid, do: SystemsRuntime.fetch_env!(:salix_agent, :drive_test_pid)
    defp state, do: Agent.get(__MODULE__, & &1)
    defp files, do: state().files

    def put(path, body, opts \\ []) do
      Agent.update(__MODULE__, fn st ->
        root = Keyword.get(opts, :root, "root-#{SystemsRuntime.Proc.unique_integer([:positive])}")
        device_published = Keyword.get(opts, :device_published, false)
        truncated = Keyword.get(opts, :truncated, false)

        st
        |> put_in([:files, path], body)
        |> put_in([:roots, path], root)
        |> put_in([:device_published, path], device_published)
        |> put_in([:truncated, path], truncated)
      end)
    end

    def set_list_error(err), do: Agent.update(__MODULE__, &Map.put(&1, :list_error, err))
    def set_read_error(err), do: Agent.update(__MODULE__, &Map.put(&1, :read_error, err))
    def set_delete_result(res), do: Agent.update(__MODULE__, &Map.put(&1, :delete_result, res))

    @impl true
    def list(group_id, path) do
      SystemsRuntime.Proc.send(pid(), {:list, group_id, path})

      case state().list_error do
        nil ->
          prefix = if path == "", do: "", else: path <> "/"

          entries =
            files()
            |> Map.keys()
            |> Enum.filter(&String.starts_with?(&1, prefix))
            |> Enum.map(fn full ->
              rel = String.replace_prefix(full, prefix, "")

              case String.split(rel, "/", parts: 2) do
                [name] ->
                  %{
                    path: full,
                    name: name,
                    kind: "file",
                    size: byte_size(files()[full]),
                    modified_at: 1
                  }

                [dir, _rest] ->
                  %{path: prefix <> dir, name: dir, kind: "dir", size: 0, modified_at: nil}
              end
            end)
            |> Enum.uniq()

          {:ok, entries}

        err ->
          {:error, err}
      end
    end

    @impl true
    def stat(_group_id, path) do
      case files()[path] do
        nil ->
          {:error, :not_found}

        body ->
          {:ok,
           %{
             path: path,
             name: Path.basename(path),
             kind: "file",
             size: byte_size(body),
             modified_at: 1,
             root: state().roots[path]
           }}
      end
    end

    @impl true
    def read(group_id, path, max_bytes) do
      SystemsRuntime.Proc.send(pid(), {:read, group_id, path})

      case state().read_error do
        nil ->
          case files()[path] do
            nil -> {:error, :not_found}
            body when byte_size(body) > max_bytes -> {:ok, binary_part(body, 0, max_bytes), true}
            body -> {:ok, body, false}
          end

        err ->
          {:error, err}
      end
    end

    @impl true
    def read_for_edit(group_id, path, max_bytes) do
      with {:ok, body, truncated} <- read(group_id, path, max_bytes) do
        {:ok, body, truncated or Map.get(state().truncated, path, false), state().roots[path]}
      end
    end

    @impl true
    def check_movable(_group_id, path) do
      if Map.get(state().device_published, path, false) do
        {:error, :device_published}
      else
        :ok
      end
    end

    @impl true
    def stream(_group_id, path) do
      case files()[path] do
        nil -> {:error, :not_found}
        body -> {:ok, [body], byte_size(body)}
      end
    end

    @impl true
    def write(group_id, path, body, size), do: write(group_id, path, body, size, [])

    @impl true
    def write(group_id, path, body, size, opts) do
      body = if is_binary(body), do: body, else: body |> Enum.to_list() |> IO.iodata_to_binary()
      SystemsRuntime.Proc.send(pid(), {:write, group_id, path, body, size, opts})
      SystemsRuntime.Proc.send(pid(), {:write, group_id, path, body, size})

      current_root = state().roots[path]

      case Keyword.fetch(opts, :if_match) do
        {:ok, expected} when expected != current_root ->
          {:error, :precondition}

        _ ->
          put(path, body)
          {:ok, %{size: byte_size(body), root: state().roots[path]}}
      end
    end

    @impl true
    def delete(group_id, path) do
      SystemsRuntime.Proc.send(pid(), {:delete, group_id, path})

      case state().delete_result do
        nil ->
          existed? = Map.has_key?(files(), path)
          Agent.update(__MODULE__, &update_in(&1.files, fn f -> Map.delete(f, path) end))
          {:ok, %{withdrawn: existed?, still_published: false}}

        res ->
          res
      end
    end

    @impl true
    def status(_group_id), do: {:ok, %{available: true, writable: true, detail: "ok"}}
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_drive = SystemsRuntime.get_env(:salix_agent, :drive_mod)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)

    start_supervised!(%{
      id: FakeDrive,
      start:
        {Agent, :start_link,
         [
           fn ->
             %{
               files: %{},
               roots: %{},
               device_published: %{},
               truncated: %{},
               list_error: nil,
               read_error: nil,
               delete_result: nil
             }
           end,
           [name: FakeDrive]
         ]}
    })

    SystemsRuntime.put_env(:salix_agent, :drive_mod, FakeDrive)
    SystemsRuntime.put_env(:salix_agent, :drive_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev_backend)
      put_or_delete_env(:salix_agent, :drive_mod, prev_drive)
      SystemsRuntime.delete_env(:salix_agent, :drive_test_pid)
    end)

    agent_id = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.create_control_agent!(agent_id)
    {:ok, ctx: %{agent_id: agent_id, group_id: "grp-drive"}}
  end

  defp put_or_delete_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp put_or_delete_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  test "reads, stats and lists go to the group's Drive", %{ctx: ctx} do
    FakeDrive.put("notes/todo.md", "buy milk")
    FakeDrive.put("notes/deep/x.txt", "x")
    FakeDrive.put("top.txt", "t")

    assert {:ok, "buy milk", false} = FileBackend.read(ctx, "/drive/notes/todo.md")
    assert_received {:read, "grp-drive", "notes/todo.md"}
    assert {:error, :not_found} = FileBackend.read(ctx, "/drive/notes/missing.md")

    assert {:ok, %{kind: "file", size: 8}} = FileBackend.stat(ctx, "/drive/notes/todo.md")
    assert {:ok, %{kind: "dir"}} = FileBackend.stat(ctx, "/drive")

    assert FileBackend.list(ctx, "/drive") ==
             ["/drive/notes/deep/x.txt", "/drive/notes/todo.md", "/drive/top.txt"]

    assert FileBackend.list(ctx, "/drive/notes") ==
             ["/drive/notes/deep/x.txt", "/drive/notes/todo.md"]

    assert FileBackend.list(ctx, "/drive/top.txt") == ["/drive/top.txt"]
    assert {:ok, [body], 8} = FileBackend.stream(ctx, "/drive/notes/todo.md")
    assert body == "buy milk"
  end

  test "a write is applied as the tool runs and returns no journal event", %{ctx: ctx} do
    assert {:ok, nil} = FileBackend.prepare_write(ctx, "/drive/out/report.md", "# hi")
    assert_received {:write, "grp-drive", "out/report.md", "# hi", 4}
    assert {:ok, "# hi", false} = FileBackend.read(ctx, "/drive/out/report.md")

    assert {:ok, nil} = FileBackend.prepare_delete(ctx, "/drive/out/report.md")
    assert_received {:delete, "grp-drive", "out/report.md"}
    assert {:error, :not_found} = FileBackend.read(ctx, "/drive/out/report.md")
  end

  test "copy and move cross between the workspace and the Drive", %{ctx: ctx} do
    agent_id = ctx.agent_id

    {:ok, event} =
      SalixAgent.AgentWorkspace.prepare_write(agent_id, "/artifacts/src.txt", "payload")

    {:ok, _} =
      SalixAgent.AgentActor.commit_workspace_operation(agent_id, "op-src", %{}, [event], [])

    # Workspace -> Drive: the Drive takes the bytes now; no event is left to commit.
    assert {:ok, [], 7} = FileBackend.prepare_copy(ctx, "/artifacts/src.txt", "/drive/dst.txt")
    assert_received {:write, "grp-drive", "dst.txt", "payload", 7}

    # Drive -> workspace: an ordinary workspace write event, body from the Drive.
    assert {:ok, [%{"type" => "vfs_write", "path" => "/artifacts/back.txt", "size" => 7}], 7} =
             FileBackend.prepare_copy(ctx, "/drive/dst.txt", "/artifacts/back.txt")

    # A move out of the Drive withdraws the source only after the copy succeeded.
    assert {:ok, [%{"type" => "vfs_write"}], 7} =
             FileBackend.prepare_move(ctx, "/drive/dst.txt", "/artifacts/moved.txt")

    assert_received {:delete, "grp-drive", "dst.txt"}
  end

  test "list returns explicit error on upstream refusal instead of empty list and glob searches /drive",
       %{ctx: ctx} do
    FakeDrive.put("notes/a.md", "alpha")
    FakeDrive.put("notes/b.txt", "beta")

    # Healthy nonexistent subprefix returns empty list.
    assert FileBackend.list(ctx, "/drive/does-not-exist") == []

    # fs.glob supports /drive via pattern prefix and explicit prefix argument.
    assert Tools.glob(%{"pattern" => "/drive/**/*.md"}, ctx) == "/drive/notes/a.md"

    assert Tools.glob(%{"pattern" => "**/*.txt", "prefix" => "/drive"}, ctx) ==
             "/drive/notes/b.txt"

    # Upstream failure surfaces as an error, never [].
    FakeDrive.set_list_error(:no_device_attached)
    assert {:error, msg} = FileBackend.list(ctx, "/drive")
    assert msg =~ "no Drive replica is attached"

    assert_raise RuntimeError, ~r/list failed:.*no Drive replica is attached/, fn ->
      Tools.list_files(%{"prefix" => "/drive"}, ctx)
    end

    assert_raise RuntimeError, ~r/list failed:.*no Drive replica is attached/, fn ->
      Tools.glob(%{"pattern" => "/drive/**/*.md"}, ctx)
    end

    # Listing succeeds, but read fails mid-grep with upstream error -> grep raises explicitly.
    FakeDrive.set_list_error(nil)
    FakeDrive.set_read_error({:retryable, :timeout})

    assert_raise RuntimeError, ~r/^fs\.grep:.*temporarily unavailable/, fn ->
      Tools.grep(%{"pattern" => "alpha", "prefix" => "/drive"}, ctx)
    end
  end

  test "tombstones do not consume DriveMount.walk entry budget and walk_timeout fails explicitly",
       %{ctx: ctx} do
    SystemsRuntime.put_env(:salix_agent, :drive_mod, __MODULE__.ShapedDrive)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_agent, :drive_test_shape) end)

    tombstones =
      for i <- 1..2_050 do
        name = "a_del_" <> String.pad_leading(Integer.to_string(i), 4, "0")
        %{path: name, name: name, kind: "tombstone", size: 0, modified_at: nil}
      end

    live = [file("z_live_1.txt"), file("z_live_2.txt")]

    SystemsRuntime.put_env(:salix_agent, :drive_test_shape, fn
      "" -> tombstones ++ live
      _ -> []
    end)

    assert FileBackend.list(ctx, "/drive") == ["/drive/z_live_1.txt", "/drive/z_live_2.txt"]

    assert Tools.list_files(%{"prefix" => "/drive"}, ctx) ==
             "/drive/z_live_1.txt\n/drive/z_live_2.txt"

    # Walk timeout mid-traversal must return an explicit error, never a partial list.
    FakeDrive.set_list_error({:retryable, :walk_timeout})
    SystemsRuntime.put_env(:salix_agent, :drive_mod, FakeDrive)

    assert {:error, msg} = FileBackend.list(ctx, "/drive")
    assert msg =~ "temporarily unavailable"
  end

  test "delete_file and move_file report honest semantics for still_published and missing paths",
       %{ctx: ctx} do
    # Missing path returns :not_found -> raises "no such file".
    assert_raise RuntimeError, ~r/^no such file: \/drive\/missing\.txt$/, fn ->
      Tools.delete_file(%{"path" => "/drive/missing.txt"}, ctx)
    end

    assert_received {:delete, "grp-drive", "missing.txt"}

    # Hosted copy withdrawn while a user device still publishes it: non-error informative reply.
    FakeDrive.put("shared.md", "hi", device_published: true)
    FakeDrive.set_delete_result({:ok, %{withdrawn: true, still_published: true}})

    {msg1, []} = Tools.delete_file(%{"path" => "/drive/shared.md"}, ctx)
    assert msg1 =~ "withdrew hosted copy"
    assert msg1 =~ "only that device can remove it"
    assert_received {:delete, "grp-drive", "shared.md"}

    # No hosted copy to withdraw, device still publishes it.
    FakeDrive.set_delete_result({:ok, %{withdrawn: false, still_published: true}})
    {msg2, []} = Tools.delete_file(%{"path" => "/drive/shared.md"}, ctx)
    assert msg2 =~ "published by a user device"
    assert msg2 =~ "only that device can remove it"
    assert_received {:delete, "grp-drive", "shared.md"}

    # Move refuses device-published source before copying, emitting zero writes or deletes.
    assert {:error, move_err} =
             FileBackend.prepare_move(ctx, "/drive/shared.md", "/artifacts/moved.md")

    assert move_err =~ "published by a user device"
    refute_received {:write, _, _, _, _}
    refute_received {:delete, _, _}

    # Concurrent race: pre-check passed, delete returns still_published: true -> copy_events are preserved
    # for both withdrawn: true and withdrawn: false.
    FakeDrive.put("raced.md", "new cloud bytes", device_published: false)
    FakeDrive.set_delete_result({:ok, %{withdrawn: true, still_published: true}})

    {raced_msg, raced_events} =
      Tools.move_file(%{"from" => "/drive/raced.md", "to" => "/artifacts/raced.md"}, ctx)

    assert raced_msg =~ "copied /drive/raced.md to /artifacts/raced.md"
    assert raced_msg =~ "withdrew the hosted copy"
    assert raced_msg =~ "only that device can remove the original"
    assert [%{"type" => "vfs_write", "path" => "/artifacts/raced.md"}] = raced_events

    FakeDrive.set_delete_result({:ok, %{withdrawn: false, still_published: true}})

    {raced_msg2, raced_events2} =
      Tools.move_file(%{"from" => "/drive/raced.md", "to" => "/artifacts/raced2.md"}, ctx)

    assert raced_msg2 =~ "copied /drive/raced.md to /artifacts/raced2.md"
    assert raced_msg2 =~ "no hosted copy to withdraw"
    assert raced_msg2 =~ "only that device can remove the original"
    assert [%{"type" => "vfs_write", "path" => "/artifacts/raced2.md"}] = raced_events2
  end

  test "edit_file passes If-Match root, rejects truncated files and missing ETags, and fails on conflict",
       %{ctx: ctx} do
    FakeDrive.put("doc.md", "hello world", root: "root-v1")

    {"edited /drive/doc.md", []} =
      Tools.edit_file(%{"path" => "/drive/doc.md", "old" => "world", "new" => "drive"}, ctx)

    assert_received {:write, "grp-drive", "doc.md", "hello drive", 11, [if_match: "root-v1"]}

    # Stale precondition fails cleanly with a human-readable Drive conflict error.
    assert {:error, "the Drive file changed since it was read"} =
             FileBackend.prepare_write(ctx, "/drive/doc.md", "stale", if_match: "root-v1")

    # Truncated (>10 MB) read must be refused without issuing any write.
    FakeDrive.put("huge.md", "hello prefix", root: "root-huge", truncated: true)

    assert_raise RuntimeError, ~r/exceeds the 10 MB edit limit/, fn ->
      Tools.edit_file(%{"path" => "/drive/huge.md", "old" => "prefix", "new" => "bad"}, ctx)
    end

    refute_received {:write, _, "huge.md", _, _, _}

    # Missing strong ETag must be refused without degrading to an unconditional write.
    FakeDrive.put("no-etag.md", "hello world", root: nil)

    assert_raise RuntimeError, ~r/without a strong version ETag/, fn ->
      Tools.edit_file(%{"path" => "/drive/no-etag.md", "old" => "world", "new" => "bad"}, ctx)
    end

    refute_received {:write, _, "no-etag.md", _, _, _}
  end

  defmodule OrgGlobAccess do
    @behaviour SalixAgent.OrganizationDriveMount
    @impl true
    def tenant_id(_ctx),
      do: {:ok, SystemsRuntime.fetch_env!(:salix_agent, :test_org_glob_tenant)}
  end

  test "glob supports /org mount when pattern starts with /org/", %{ctx: _ctx} do
    tenant_id = "ten-org-glob-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    prev_access = SystemsRuntime.get_env(:salix_agent, :organization_drive_access)

    SystemsRuntime.put_env(:salix_agent, :test_org_glob_tenant, tenant_id)
    SystemsRuntime.put_env(:salix_agent, :organization_drive_access, OrgGlobAccess)

    on_exit(fn ->
      put_or_delete_env(:salix_agent, :organization_drive_access, prev_access)
      SystemsRuntime.delete_env(:salix_agent, :test_org_glob_tenant)
    end)

    {:ok, ref} = SalixStore.Blob.put(tenant_id, "# org note")
    :ok = SalixStore.OrganizationDrive.put(tenant_id, "docs/plan.md", nil, ref)

    tid = SalixStore.Ids.new_tenant_id()
    gid = SalixStore.Ids.new_group_id(tid)
    aid = SalixStore.Ids.new_agent_id(gid)

    org_ctx = %{
      agent_id: aid,
      group_id: gid,
      privacy_cft_policy: :ordinary,
      collaboration_policy: :ordinary
    }

    assert Tools.glob(%{"pattern" => "/org/**/*.md"}, org_ctx) == "/org/docs/plan.md"

    # Root-level /org/*.md also matches /org/**/*.md (zero-level /**/ expansion).
    {:ok, root_ref} = SalixStore.Blob.put(tenant_id, "# root org note")
    :ok = SalixStore.OrganizationDrive.put(tenant_id, "root.md", nil, root_ref)

    assert Tools.glob(%{"pattern" => "/org/**/*.md"}, org_ctx) ==
             "/org/docs/plan.md\n/org/root.md"

    # Mount-prefix lookalike directory (/org/orgdocs) must not be stripped to /org/docs.
    {:ok, orgdocs_ref} = SalixStore.Blob.put(tenant_id, "# orgdocs")
    :ok = SalixStore.OrganizationDrive.put(tenant_id, "orgdocs/a.md", nil, orgdocs_ref)
    assert Tools.glob(%{"pattern" => "/org/orgdocs/*.md"}, org_ctx) == "/org/orgdocs/a.md"
  end

  test "glob matches zero-level /**/ and repeated /**/**/, extracts exact static prefixes, fails on mid-walk subdir error, and self-move preserves Drive file",
       %{ctx: ctx} do
    FakeDrive.put("root.md", "top")
    FakeDrive.put("notes/sub/deep.md", "deep")
    FakeDrive.put("notes/a.txt", "txt")

    assert Tools.glob(%{"pattern" => "/drive/**/*.md"}, ctx) ==
             "/drive/notes/sub/deep.md\n/drive/root.md"

    assert Tools.glob(%{"pattern" => "/drive/**/**/*.md"}, ctx) ==
             "/drive/notes/sub/deep.md\n/drive/root.md"

    # Deep static prefix avoids listing root, and /drive/driveway must not strip to /drive/way.
    prev_mod = SystemsRuntime.get_env(:salix_agent, :drive_mod)
    prev_pid = SystemsRuntime.get_env(:salix_agent, :drive_test_pid)
    prev_shape = SystemsRuntime.get_env(:salix_agent, :drive_test_shape)

    SystemsRuntime.put_env(:salix_agent, :drive_test_pid, SystemsRuntime.Proc.self())

    SystemsRuntime.put_env(:salix_agent, :drive_test_shape, fn
      "notes/sub" -> {:ok, [file("notes/sub/deep.md")]}
      "driveway" -> {:ok, [file("driveway/car.md")]}
      other -> flunk("unexpected static prefix #{inspect(other)}")
    end)

    SystemsRuntime.put_env(:salix_agent, :drive_mod, __MODULE__.ShapedDrive)

    try do
      assert Tools.glob(%{"pattern" => "/drive/notes/sub/*.md"}, ctx) ==
               "/drive/notes/sub/deep.md"

      assert Tools.glob(%{"pattern" => "/drive/driveway/*.md"}, ctx) ==
               "/drive/driveway/car.md"

      # Mid-walk failure: root succeeds with file + subdir, subdir fails with 503 -> must error, never return partial list.
      SystemsRuntime.put_env(:salix_agent, :drive_test_shape, fn
        "" -> {:ok, [file("root.txt"), dir("sub")]}
        "sub" -> {:error, {:retryable, {:status, 503}}}
      end)

      assert {:error, msg} = FileBackend.list(ctx, "/drive")
      assert msg =~ "temporarily unavailable"
    after
      put_or_delete_env(:salix_agent, :drive_mod, prev_mod)
      put_or_delete_env(:salix_agent, :drive_test_pid, prev_pid)
      put_or_delete_env(:salix_agent, :drive_test_shape, prev_shape)
    end

    assert_received {:list, "notes/sub"}
    assert_received {:list, "driveway"}

    # Self-move on /drive must be a no-op that never deletes the file.
    assert {:ok, [], 3} = FileBackend.prepare_move(ctx, "/drive/root.md", "/drive/root.md")
    assert {:ok, [], 3} = FileBackend.prepare_move(ctx, "/drive//root.md", "/drive/root.md")
    refute_received {:write, _, "root.md", _, _, _}
    refute_received {:delete, _, "root.md"}
    assert {:ok, "top", false} = FileBackend.read(ctx, "/drive/root.md")

    # grep must not swallow Drive errors merely because the message contains "does not exist".
    FakeDrive.set_read_error("storage bucket does not exist")

    assert_raise RuntimeError, ~r/storage bucket does not exist/, fn ->
      Tools.grep(%{"pattern" => "top", "prefix" => "/drive"}, ctx)
    end
  end

  test "spool cleans up on brutal kill and sweeps orphaned stale files without deleting live-owner files",
       %{ctx: ctx} do
    spool_dir =
      Path.join(
        System.tmp_dir!(),
        "salix-drive-spool-test-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    File.mkdir_p!(spool_dir)
    prev_dir = SystemsRuntime.get_env(:salix_agent, :drive_spool_dir)
    prev_watcher = SystemsRuntime.get_env(:salix_agent, :drive_spool_watcher_pid)
    test_pid = SystemsRuntime.Proc.self()

    SystemsRuntime.put_env(:salix_agent, :drive_spool_dir, spool_dir)
    SystemsRuntime.put_env(:salix_agent, :drive_spool_watcher_pid, test_pid)

    on_exit(fn ->
      put_or_delete_env(:salix_agent, :drive_spool_dir, prev_dir)
      put_or_delete_env(:salix_agent, :drive_spool_watcher_pid, prev_watcher)
      File.rm_rf(spool_dir)
    end)

    # Seed one orphaned stale file (dead/non-pid name, >15m old) and one live-owner old file.
    old_epoch = (SystemsClock.timestamp(:utc_datetime_usec) |> DateTime.to_unix(:second)) - 3600
    orphan_path = Path.join(spool_dir, "orphan-stale-1")

    live_pid_tag =
      test_pid
      |> :erlang.pid_to_list()
      |> to_string()
      |> String.trim_leading("<")
      |> String.trim_trailing(">")

    live_path = Path.join(spool_dir, "p-#{live_pid_tag}-99999")
    File.write!(orphan_path, "old")
    File.write!(live_path, "active")
    :ok = File.touch!(orphan_path, old_epoch)
    :ok = File.touch!(live_path, old_epoch)

    stream =
      Stream.resource(
        fn -> :ready end,
        fn
          :ready ->
            {["chunk1"], :wait}

          :wait ->
            SystemsRuntime.Proc.send(test_pid, :spooled_started)

            receive do
              :never -> {:halt, :done}
            end
        end,
        fn _ -> :ok end
      )

    worker =
      SystemsRuntime.Proc.spawn(fn ->
        DriveMount.prepare_write_stream(ctx, "/drive/big.bin", stream)
      end)

    mon = SystemsRuntime.Proc.monitor(worker)
    receive do: (:spooled_started -> :ok)

    # Sweep ran on spool start: orphan deleted, live-owner file preserved.
    refute File.exists?(orphan_path)
    assert File.exists?(live_path)

    SystemsRuntime.Proc.exit(worker, :kill)
    receive do: ({:DOWN, ^mon, :process, ^worker, :killed} -> :ok)
    receive do: ({:spool_cleaned, cleaned_path} -> refute File.exists?(cleaned_path))
  end

  defmodule ShapedDrive do
    @moduledoc "A Drive whose tree shape is a function, to probe the listing bounds."
    @behaviour SalixAgent.Drive

    @impl true
    def list(_group_id, path) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_agent, :drive_test_pid),
        {:list, path}
      )

      shape = SystemsRuntime.fetch_env!(:salix_agent, :drive_test_shape)

      case shape.(path) do
        {:ok, _} = ok -> ok
        {:error, _} = err -> err
        entries when is_list(entries) -> {:ok, entries}
      end
    end

    @impl true
    def stat(_group_id, _path), do: {:error, :not_found}

    @impl true
    def read(_group_id, path, max_bytes) do
      case SystemsRuntime.get_env(:salix_agent, :drive_test_read) do
        fun when is_function(fun, 2) -> fun.(path, max_bytes)
        fun when is_function(fun, 1) -> fun.(path)
        _ -> {:error, :not_found}
      end
    end

    @impl true
    def stream(_group_id, _path), do: {:error, :not_found}
    @impl true
    def write(_group_id, _path, _body, _size), do: {:error, :drive_not_configured}
    @impl true
    def delete(_group_id, _path), do: {:error, :drive_not_configured}
    @impl true
    def status(_group_id), do: {:ok, %{available: true, writable: false, detail: "shaped"}}
  end

  defp dir(path),
    do: %{path: path, name: Path.basename(path), kind: "dir", size: 0, modified_at: nil}

  defp file(path),
    do: %{path: path, name: Path.basename(path), kind: "file", size: 1, modified_at: nil}

  test "describe distinguishes online device budget from offline probe budget" do
    assert DriveMount.describe({:retryable, :probe_budget_exceeded}) =~ "too many online devices"

    assert DriveMount.describe({:retryable, :offline_probe_budget_exceeded}) =~
             "unsynced offline entries"
  end

  test "subdir walk_timeout stops walk immediately and surfaces partial results with truncation notice across list_files, glob, and grep",
       %{ctx: ctx} do
    SystemsRuntime.put_env(:salix_agent, :drive_mod, __MODULE__.ShapedDrive)

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_agent, :drive_test_shape)
      SystemsRuntime.delete_env(:salix_agent, :drive_test_read)
    end)

    SystemsRuntime.put_env(:salix_agent, :drive_test_shape, fn
      "" -> {:ok, [file("root.md"), dir("fast"), dir("slow1"), dir("slow2")]}
      "fast" -> {:ok, [file("fast/note.md")]}
      "slow1" -> {:error, {:retryable, :walk_timeout}}
      "slow2" -> flunk("must stop walk immediately on walk_timeout")
    end)

    SystemsRuntime.put_env(:salix_agent, :drive_test_read, fn
      "root.md", _max -> {:ok, "needle line", false}
      "fast/note.md", _max -> {:ok, "other", false}
      _path, _max -> {:error, :not_found}
    end)

    assert {:partial, ["/drive/fast/note.md", "/drive/root.md"], notice} =
             FileBackend.list(ctx, "/drive")

    assert notice =~ "/drive/slow1"
    assert notice =~ "/drive/slow2"
    assert notice =~ "incomplete"

    list_out = Tools.list_files(%{"prefix" => "/drive"}, ctx)
    assert list_out =~ "/drive/fast/note.md"
    assert list_out =~ "/drive/root.md"
    assert list_out =~ "[fs.list_files truncated:"
    assert list_out =~ "/drive/slow1"

    glob_hit = Tools.glob(%{"pattern" => "/drive/**/*.md"}, ctx)
    assert glob_hit =~ "/drive/fast/note.md"
    assert glob_hit =~ "/drive/root.md"
    assert glob_hit =~ "[fs.glob truncated:"

    glob_miss = Tools.glob(%{"pattern" => "/drive/**/*.pdf"}, ctx)
    assert glob_miss =~ "[fs.glob truncated:"
    assert glob_miss =~ "/drive/slow1"

    grep_hit = Tools.grep(%{"pattern" => "needle", "prefix" => "/drive"}, ctx)
    assert String.starts_with?(grep_hit, "/drive/root.md:1:needle line\n[fs.grep truncated: ")

    grep_miss = Tools.grep(%{"pattern" => "absent", "prefix" => "/drive"}, ctx)
    assert String.starts_with?(grep_miss, "[fs.grep truncated: ")

    # Root with only subdirectories and no top-level files still surfaces the truncation notice.
    SystemsRuntime.put_env(:salix_agent, :drive_test_shape, fn
      "" -> {:ok, [dir("sub_a"), dir("sub_b")]}
      "sub_a" -> {:error, {:retryable, :walk_timeout}}
      "sub_b" -> flunk("must stop walk immediately on walk_timeout")
    end)

    dirs_only_out = Tools.list_files(%{"prefix" => "/drive"}, ctx)
    assert String.starts_with?(dirs_only_out, "[fs.list_files truncated: ")
    assert dirs_only_out =~ "/drive/sub_a, /drive/sub_b"
  end

  defmodule TruncatingDrive do
    @behaviour SalixAgent.Drive

    @impl true
    def list(_group_id, path), do: list("", path, [])

    @impl true
    def list(_group_id, _path, opts) do
      if ref = Keyword.get(opts, :truncated_ref), do: :atomics.put(ref, 1, 1)

      {:ok,
       [
         %{
           path: "big/page_item.md",
           name: "page_item.md",
           kind: "file",
           size: 5,
           modified_at: 1
         }
       ]}
    end

    @impl true
    def list_opts(_group_id), do: [truncated_ref: :atomics.new(1, [])]

    @impl true
    def walk_truncated?(opts) do
      case Keyword.get(opts, :truncated_ref) do
        nil -> false
        ref -> :atomics.get(ref, 1) != 0
      end
    end

    @impl true
    def stat(_group_id, _path), do: {:error, :not_found}
    @impl true
    def read(_group_id, _path, _max_bytes), do: {:error, :not_found}
    @impl true
    def stream(_group_id, _path), do: {:error, :not_found}
    @impl true
    def write(_group_id, _path, _body, _size), do: {:error, :drive_not_configured}
    @impl true
    def delete(_group_id, _path), do: {:error, :drive_not_configured}
    @impl true
    def status(_group_id), do: {:ok, %{available: true, writable: false, detail: "trunc"}}
  end

  test "Drive.walk_truncated?/1 surfaces partial results from DriveMount.list/2 on directory page limit",
       %{ctx: ctx} do
    SystemsRuntime.put_env(:salix_agent, :drive_mod, __MODULE__.TruncatingDrive)

    assert {:partial, ["/drive/big/page_item.md"], notice} = DriveMount.list(ctx, "/drive")
    assert notice =~ "page limit"
    assert notice =~ "incomplete"
  end

  defmodule ProbeBudgetExceedingDrive do
    @behaviour SalixAgent.Drive

    @impl true
    def list(_group_id, path), do: list("", path, [])

    @impl true
    def list(_group_id, "", _opts) do
      {:ok,
       [
         %{path: "a", name: "a", kind: "dir", size: 0, modified_at: 1},
         %{path: "b", name: "b", kind: "dir", size: 0, modified_at: 1},
         %{path: "c", name: "c", kind: "dir", size: 0, modified_at: 1}
       ]}
    end

    def list(_group_id, "a", _opts) do
      {:ok, [%{path: "a/one.md", name: "one.md", kind: "file", size: 1, modified_at: 1}]}
    end

    def list(_group_id, "b", _opts), do: {:error, {:retryable, :offline_probe_budget_exceeded}}

    def list(_group_id, "c", _opts) do
      {:ok, [%{path: "c/three.md", name: "three.md", kind: "file", size: 1, modified_at: 1}]}
    end

    @impl true
    def list_opts(_group_id), do: []
    @impl true
    def walk_truncated?(_opts), do: false
    @impl true
    def stat(_group_id, _path), do: {:error, :not_found}
    @impl true
    def read(_group_id, _path, _max_bytes), do: {:error, :not_found}
    @impl true
    def stream(_group_id, _path), do: {:error, :not_found}
    @impl true
    def write(_group_id, _path, _body, _size), do: {:error, :drive_not_configured}
    @impl true
    def delete(_group_id, _path), do: {:error, :drive_not_configured}
    @impl true
    def status(_group_id), do: {:ok, %{available: true, writable: false, detail: "ok"}}
  end

  test "DriveMount.list/2 skips subdirectory on offline_probe_budget_exceeded and returns partial sibling results",
       %{ctx: ctx} do
    SystemsRuntime.put_env(:salix_agent, :drive_mod, __MODULE__.ProbeBudgetExceedingDrive)

    assert {:partial, ["/drive/a/one.md", "/drive/c/three.md"], notice} =
             DriveMount.list(ctx, "/drive")

    assert notice =~ "offline probe budget"
    assert notice =~ "/drive/b"
    assert notice =~ "incomplete"
  end

  test "DriveMount.list/2 returns partial with notice when entry or request listing budget is exceeded",
       %{ctx: ctx} do
    SystemsRuntime.put_env(:salix_agent, :drive_mod, __MODULE__.ShapedDrive)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_agent, :drive_test_shape) end)

    # 1) Exceeds @max_listed_entries (2,000) in root -> returns {:partial, 2000 paths, notice}.
    many_files =
      for i <- 1..2_005 do
        name = "f_" <> String.pad_leading(Integer.to_string(i), 4, "0") <> ".txt"
        file(name)
      end

    SystemsRuntime.put_env(:salix_agent, :drive_test_shape, fn
      "" -> {:ok, many_files}
      _ -> {:ok, []}
    end)

    assert {:partial, paths, notice} = DriveMount.list(ctx, "/drive")
    assert length(paths) == 2_000
    assert notice =~ "listing limit"
    assert notice =~ "incomplete"

    # 2) Exceeds @max_list_requests (256) with queued subdirs -> returns {:partial, ..., notice}.
    many_dirs =
      for i <- 1..260 do
        dir("d_" <> String.pad_leading(Integer.to_string(i), 3, "0"))
      end

    SystemsRuntime.put_env(:salix_agent, :drive_test_shape, fn
      "" -> {:ok, many_dirs}
      d -> {:ok, [file("#{d}/item.txt")]}
    end)

    assert {:partial, req_paths, req_notice} = DriveMount.list(ctx, "/drive")
    assert length(req_paths) == 255
    assert req_notice =~ "listing limit"
    assert req_notice =~ "/drive/d_256"
    assert req_notice =~ "incomplete"
  end
end
