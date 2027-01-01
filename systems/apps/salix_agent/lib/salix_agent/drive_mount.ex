defmodule SalixAgent.DriveMount do
  @moduledoc """
  The `/drive/...` mount of `SalixAgent.FileBackend`: the user's Comma Drive,
  through `SalixAgent.Drive`.

  Unlike the workspace and skill mounts, a write here is an effect on a
  store outside Salix, performed when the tool runs and not deferred to the
  round's commit: there is no content-addressed staging area on the far side
  whose orphans would be harmless, and a deferred publish could neither be
  retried idempotently nor read back within the same round. So the
  `prepare_*` functions return no journal event (`{:ok, nil}`) once the
  Drive has acknowledged the change, the way `calendar.create_event` leaves
  no VFS event either.

  Paths are validated here and handed to the port relative to the Drive
  root; the control plane validates them again.
  """

  alias SalixAgent.{Drive, StorageAuthorization}
  alias SalixStore.Blob

  @prefix "/drive"
  # Entries a recursive listing stops at, directories included: a Drive can
  # be far larger than an agent workspace, `fs.list_files` returns one flat
  # list, and every directory met is one more control-plane call. Depth
  # bounds nothing on its own (a wide tree is flat), so the entry budget is
  # charged for directories as they are queued, and the request budget caps
  # the calls a single listing may make whatever the tree's shape.
  @max_listed_entries 2_000
  @max_list_requests 256
  @max_list_depth 32
  # Bytes a streamed write may spool before it is refused: the control
  # plane's own per-write cap.
  @max_stream_write_bytes 1024 * 1024 * 1024
  @spool_chunk_bytes 256 * 1024
  @stale_spool_seconds 15 * 60
  @stale_spool_sweep_limit 32
  @stale_spool_scan_limit 256
  @stale_spool_sweep_interval_ms 60_000
  @spool_clock_table :salix_drive_spool_clock

  @doc false
  def create_spool_clock_table do
    case :ets.whereis(@spool_clock_table) do
      :undefined ->
        :ets.new(@spool_clock_table, [
          :named_table,
          :public,
          :set,
          {:read_concurrency, true},
          {:write_concurrency, true}
        ])

      tid ->
        tid
    end
  end

  @doc "The mount prefix."
  @spec prefix() :: String.t()
  def prefix, do: @prefix

  @doc "True when a path is in the Drive mount."
  @spec matches?(term()) :: boolean()
  def matches?(path) when is_binary(path) do
    path = clean(path)
    path == @prefix or String.starts_with?(path, @prefix <> "/")
  end

  def matches?(_path), do: false

  @doc "True when the mount has a product behind it."
  @spec available?() :: boolean()
  def available?, do: Drive.configured?()

  @spec read(map(), String.t()) :: {:ok, binary(), boolean()} | {:error, term()}
  def read(ctx, path) do
    with {:ok, rel} <- file_path(path) do
      case Drive.read(ctx, rel, Blob.max_bytes()) do
        {:ok, body, truncated} -> {:ok, body, truncated}
        {:error, _} = error -> refusal(error)
      end
    end
  end

  @spec read_for_edit(map(), String.t()) :: {:ok, binary(), String.t()} | {:error, term()}
  def read_for_edit(ctx, path) do
    with {:ok, rel} <- file_path(path) do
      case Drive.read_for_edit(ctx, rel, Blob.max_bytes()) do
        {:ok, _body, true, _root} ->
          {:error, "#{path} exceeds the 10 MB edit limit; use fs.write_file instead"}

        {:ok, body, false, root} when is_binary(root) and root != "" ->
          {:ok, body, root}

        {:ok, _body, false, _missing_root} ->
          {:error, "cannot safely edit #{path} without a strong version ETag"}

        {:error, _} = error ->
          refusal(error)
      end
    end
  end

  @spec check_movable(map(), String.t()) :: :ok | {:error, term()}
  def check_movable(ctx, path) do
    with {:ok, rel} <- file_path(path) do
      case Drive.check_movable(ctx, rel) do
        :ok ->
          :ok

        {:error, :device_published} ->
          {:error,
           "#{path} is published by a user device and cannot be moved from the cloud mount"}

        {:error, _} = error ->
          refusal(error)
      end
    end
  end

  @spec stream(map(), String.t()) ::
          {:ok, Enumerable.t(), non_neg_integer()} | {:error, term()}
  def stream(ctx, path) do
    with {:ok, stream, size} <- stream_with_optional_size(ctx, path) do
      {:ok, stream, size || 0}
    end
  end

  @doc """
  Stream a Drive file while preserving `nil` size when the Drive backend did
  not report `Content-Length` (used by callers that need exact byte counts
  such as `SalixAgent.Colab.Transfer`).
  """
  @spec stream_with_optional_size(map(), String.t()) ::
          {:ok, Enumerable.t(), non_neg_integer() | nil} | {:error, term()}
  def stream_with_optional_size(ctx, path) do
    with {:ok, rel} <- file_path(path) do
      case Drive.stream(ctx, rel) do
        {:ok, stream, size} when is_integer(size) -> {:ok, stream, size}
        {:ok, stream, nil} -> {:ok, stream, nil}
        {:error, _} = error -> refusal(error)
      end
    end
  end

  @doc """
  Lists visible file paths under `prefix` inside the Drive mount, returning
  `{:partial, paths, notice}` if a subdirectory hits `:walk_timeout` after the
  root listing succeeds, or `{:error, message}` when the mount is unconfigured
  or the upstream Drive refuses the listing instead of silently returning `[]`.
  """
  @spec list(map(), String.t()) ::
          [String.t()] | {:partial, [String.t()], String.t()} | {:error, term()}
  def list(ctx, prefix) do
    cond do
      not (is_binary(prefix) and matches?(prefix)) ->
        []

      not available?() ->
        {:error, describe(:drive_not_configured)}

      true ->
        start = relative(prefix)
        list_opts = Drive.list_opts(ctx)

        case walk(
               ctx,
               [{start, 0}],
               [],
               %{entries: 0, requests: 0, skipped: [], truncated?: false},
               list_opts,
               start
             ) do
          {:ok, []} when start != "" ->
            if Drive.walk_truncated?(list_opts) do
              {:partial, [], walk_truncated_notice(clean(prefix))}
            else
              list_single_file_or_empty(ctx, start, list_opts)
            end

          {:ok, paths} ->
            sorted = paths |> Enum.uniq() |> Enum.sort()

            if Drive.walk_truncated?(list_opts) do
              {:partial, sorted, walk_truncated_notice(clean(prefix))}
            else
              sorted
            end

          {:partial, paths, unscanned_dirs, :timeout} ->
            {:partial, paths |> Enum.uniq() |> Enum.sort(),
             walk_timeout_notice(clean(prefix), unscanned_dirs)}

          {:partial, paths, skipped_dirs, :probe_budget} ->
            {:partial, paths |> Enum.uniq() |> Enum.sort(),
             walk_probe_budget_notice(clean(prefix), skipped_dirs)}

          {:partial, paths, unscanned_dirs, :budget} ->
            {:partial, paths |> Enum.uniq() |> Enum.sort(),
             walk_budget_notice(clean(prefix), unscanned_dirs)}

          {:error, :not_found} when start != "" ->
            list_single_file_or_empty(ctx, start, list_opts)

          {:error, _} = error ->
            refusal(error)
        end
    end
  end

  defp walk_timeout_notice(scope, unscanned_dirs) do
    count = length(unscanned_dirs)
    sample = unscanned_dirs |> Enum.take(3) |> Enum.join(", ")
    shown = String.slice(if(count > 3, do: sample <> ", ...", else: sample), 0, 512)
    noun = if count == 1, do: "1 subdirectory", else: "#{count} subdirectories"
    narrower = if scope == "/", do: "/drive/<folder>", else: "#{scope}/<folder>"

    "listing #{scope} reached the walk time limit before scanning #{noun} (#{shown}); results are incomplete — retry with a narrower #{narrower} prefix"
  end

  defp walk_probe_budget_notice(scope, skipped_dirs) do
    count = length(skipped_dirs)
    sample = skipped_dirs |> Enum.take(3) |> Enum.join(", ")
    shown = String.slice(if(count > 3, do: sample <> ", ...", else: sample), 0, 512)
    noun = if count == 1, do: "1 subdirectory", else: "#{count} subdirectories"
    narrower = if scope == "/", do: "/drive/<folder>", else: "#{scope}/<folder>"

    "listing #{scope} reached the offline probe budget before scanning #{noun} (#{shown}); results are incomplete — retry with a narrower #{narrower} prefix"
  end

  defp walk_truncated_notice(scope) do
    narrower = if scope == "/", do: "/drive/<folder>", else: "#{scope}/<folder>"

    "listing #{scope} reached a directory page limit or partial view truncation; results are incomplete — retry with a narrower #{narrower} prefix"
  end

  defp walk_budget_notice(scope, unscanned_dirs) do
    narrower = if scope == "/", do: "/drive/<folder>", else: "#{scope}/<folder>"

    case unscanned_dirs do
      [] ->
        "listing #{scope} reached the Drive listing limit (#{@max_listed_entries} entries, #{@max_list_requests} directories, or #{@max_list_depth} levels); results are incomplete — retry with a narrower #{narrower} prefix"

      dirs ->
        count = length(dirs)
        sample = dirs |> Enum.take(3) |> Enum.join(", ")
        shown = String.slice(if(count > 3, do: sample <> ", ...", else: sample), 0, 512)
        noun = if count == 1, do: "1 subdirectory", else: "#{count} subdirectories"

        "listing #{scope} reached the Drive listing limit (#{@max_listed_entries} entries, #{@max_list_requests} directories, or #{@max_list_depth} levels) before scanning #{noun} (#{shown}); results are incomplete — retry with a narrower #{narrower} prefix"
    end
  end

  defp list_single_file_or_empty(ctx, start, list_opts) do
    case Drive.stat(ctx, start, Keyword.put(list_opts, :skip_dir_probe, true)) do
      {:ok, %{kind: "file"}} -> [absolute(start)]
      {:ok, %{kind: _other}} -> []
      {:error, :not_found} -> []
      {:error, _} = error -> refusal(error)
    end
  end

  @doc """
  Every file path under `prefix`, walking directories breadth-first up to a
  bound (`#{@max_listed_entries}` entries, files and directories alike, and
  `#{@max_list_requests}` directory listings). Answers `[]` unless the prefix
  is inside the mount: `fs.glob` and `fs.grep` over the whole tree do not
  sweep the Drive, which can be far larger than the workspace; list
  `/drive/...` explicitly.
  """
  @spec file_paths(map(), String.t()) :: [String.t()]
  def file_paths(ctx, prefix) do
    if is_binary(prefix) and matches?(prefix) do
      case list(ctx, prefix) do
        paths when is_list(paths) -> paths
        {:partial, paths, _notice} -> paths
        {:error, _} -> []
      end
    else
      []
    end
  rescue
    _ -> []
  end

  @spec stat(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def stat(ctx, path) do
    rel = relative(path)

    cond do
      rel == "" ->
        {:ok, %{kind: "dir", size: 0, path: @prefix}}

      true ->
        with {:ok, rel} <- file_path(path) do
          case Drive.stat(ctx, rel) do
            {:ok, entry} ->
              {:ok,
               %{
                 kind: entry.kind,
                 size: entry.size,
                 modified_at: entry[:modified_at],
                 path: absolute(rel)
               }}

            {:error, _} = error ->
              refusal(error)
          end
        end
    end
  end

  @doc "Publishes `content` at `path`; no journal event comes back."
  @spec prepare_write(map(), String.t(), binary(), keyword()) :: {:ok, nil} | {:error, term()}
  def prepare_write(ctx, path, content, opts \\ []) when is_binary(content) and is_list(opts) do
    with {:ok, rel} <- file_path(path),
         :ok <- authorize(ctx, path, "drive_write"),
         {:ok, _result} <- refusal(Drive.write(ctx, rel, content, byte_size(content), opts)) do
      {:ok, nil}
    end
  end

  @doc """
  Publishes a stream at `path`. The Drive needs the size before the first
  byte, so the stream is spooled to a bounded temporary file first.
  Supports `if_none_match: true` for atomic conditional creation.
  """
  @spec prepare_write_stream(map(), String.t(), Enumerable.t(), keyword()) ::
          {:ok, nil} | {:error, term()}
  def prepare_write_stream(ctx, path, stream, opts \\ []) do
    with {:ok, rel} <- file_path(path),
         :ok <- authorize(ctx, path, "drive_write") do
      spool(stream, fn spooled, size ->
        case Drive.write(ctx, rel, spooled, size, opts) do
          {:ok, _result} ->
            {:ok, nil}

          {:error, :precondition} when opts != [] ->
            if Keyword.get(opts, :if_none_match) == true,
              do: {:error, :destination_exists},
              else: refusal({:error, :precondition})

          error ->
            refusal(error)
        end
      end)
    end
  end

  @doc "Withdraws the Drive's version of `path`; no journal event comes back."
  @spec prepare_delete(map(), String.t()) ::
          {:ok, nil | {:still_published, boolean()}} | {:error, term()}
  def prepare_delete(ctx, path) do
    with {:ok, rel} <- file_path(path),
         :ok <- authorize(ctx, path, "drive_delete"),
         {:ok, result} <- refusal(Drive.delete(ctx, rel)) do
      case result do
        %{withdrawn: false, still_published: false} ->
          {:error, :not_found}

        %{withdrawn: withdrawn, still_published: true} ->
          {:ok, {:still_published, withdrawn == true}}

        _ ->
          {:ok, nil}
      end
    end
  end

  # ---- paths ----

  @doc "The Drive-relative form of a mount path (`\"\"` for the root)."
  @spec relative(String.t()) :: String.t()
  def relative(path) do
    case clean(path) do
      @prefix -> ""
      @prefix <> "/" <> rest -> rest
      _other -> ""
    end
  end

  defp absolute(""), do: @prefix
  defp absolute(rel), do: @prefix <> "/" <> rel

  # A file path: inside the mount, not the root, no empty or dot components.
  defp file_path(path) do
    rel = relative(path)

    cond do
      not matches?(path) ->
        {:error, :not_found}

      rel == "" ->
        {:error, "#{@prefix} is a directory"}

      String.contains?(rel, "\0") ->
        {:error, "invalid drive path"}

      Enum.any?(String.split(rel, "/"), &(&1 in ["", ".", ".."])) ->
        {:error, "invalid drive path"}

      true ->
        {:ok, rel}
    end
  end

  defp clean(path), do: Path.expand(to_string(path || ""), "/")

  # ---- listing ----

  # Breadth-first over a queue of directories. Every entry met, file or
  # directory, spends one unit of the entry budget, and every listing spends
  # one of the request budget; a directory met after the entry budget is
  # exhausted is not queued, so a wide flat tree costs one listing, not one
  # per child.
  defp walk(_ctx, [], acc, %{skipped: skipped, truncated?: truncated?}, _list_opts, _start) do
    cond do
      skipped != [] ->
        {:partial, Enum.reverse(acc), skipped |> Enum.reverse() |> Enum.uniq(), :probe_budget}

      truncated? ->
        {:partial, Enum.reverse(acc), [], :budget}

      true ->
        {:ok, Enum.reverse(acc)}
    end
  end

  defp walk(ctx, [{dir, depth} | rest], acc, budget, list_opts, start) do
    cond do
      budget.entries >= @max_listed_entries or budget.requests >= @max_list_requests ->
        unscanned =
          (Enum.reverse(budget.skipped) ++
             Enum.map([{dir, depth} | rest], fn {d, _} -> absolute(d) end))
          |> Enum.uniq()

        {:partial, Enum.reverse(acc), unscanned, :budget}

      depth > @max_list_depth ->
        walk(ctx, rest, acc, %{budget | truncated?: true}, list_opts, start)

      true ->
        budget = %{budget | requests: budget.requests + 1}

        case Drive.list(ctx, dir, list_opts) do
          {:ok, entries} ->
            room = max(@max_listed_entries - budget.entries, 0)

            {admitted, overflow} =
              entries
              |> Enum.filter(&(&1.kind in ["file", "dir"]))
              |> Enum.sort_by(& &1.path)
              |> Enum.split(room)

            {files, dirs} =
              Enum.reduce(admitted, {[], []}, fn entry, {files, dirs} ->
                case entry.kind do
                  "file" -> {[absolute(entry.path) | files], dirs}
                  "dir" -> {files, [{entry.path, depth + 1} | dirs]}
                end
              end)

            walk(
              ctx,
              rest ++ Enum.reverse(dirs),
              Enum.reverse(Enum.sort(files)) ++ acc,
              %{
                budget
                | entries: budget.entries + length(admitted),
                  truncated?: budget.truncated? or overflow != []
              },
              list_opts,
              start
            )

          {:error, :not_found} when dir != start ->
            walk(ctx, rest, acc, budget, list_opts, start)

          {:error, {:retryable, :offline_probe_budget_exceeded}} when dir != start ->
            walk(
              ctx,
              rest,
              acc,
              %{budget | skipped: [absolute(dir) | budget.skipped]},
              list_opts,
              start
            )

          {:error, {:retryable, :walk_timeout}} when dir != start ->
            unscanned =
              (Enum.reverse(budget.skipped) ++
                 Enum.map([{dir, depth} | rest], fn {d, _} -> absolute(d) end))
              |> Enum.uniq()

            {:partial, Enum.reverse(acc), unscanned, :timeout}

          {:error, _reason} = error ->
            error
        end
    end
  end

  # ---- writes ----

  defp authorize(ctx, path, event_type) do
    StorageAuthorization.authorize_write(%{
      agent_id: Map.get(ctx, :agent_id) || Map.get(ctx, "agent_id"),
      events: [%{"type" => event_type, "path" => path}],
      billing_context: Map.get(ctx, :billing_context) || Map.get(ctx, "billing_context") || %{},
      entrypoint: "storage_write",
      actor_type: "tool"
    })
  end

  defp spool(stream, fun) do
    dir = SystemsRuntime.get_env(:salix_agent, :drive_spool_dir, default_spool_dir())

    File.mkdir_p!(dir)
    sweep_stale_spools(dir)

    caller = SystemsRuntime.Proc.self()

    pid_tag =
      caller
      |> :erlang.pid_to_list()
      |> to_string()
      |> String.trim_leading("<")
      |> String.trim_trailing(">")

    spooled =
      Path.join(
        dir,
        "p-#{pid_tag}-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    done_ref = SystemsRuntime.Proc.make_ref()
    watcher_notify = SystemsRuntime.get_env(:salix_agent, :drive_spool_watcher_pid)

    watcher =
      SystemsRuntime.Proc.spawn(fn ->
        mon = SystemsRuntime.Proc.monitor(caller)

        receive do
          {:DOWN, ^mon, :process, ^caller, _reason} ->
            _ = File.rm(spooled)

            if is_pid(watcher_notify),
              do: SystemsRuntime.Proc.send(watcher_notify, {:spool_cleaned, spooled})

            :ok

          {^done_ref, :done} ->
            SystemsRuntime.Proc.demonitor(mon, [:flush])
            :ok
        end
      end)

    try do
      size =
        File.open!(spooled, [:write, :binary], fn io ->
          Enum.reduce(stream, 0, fn chunk, size ->
            chunk = IO.iodata_to_binary(chunk)
            size = size + byte_size(chunk)
            if size > @max_stream_write_bytes, do: throw(:too_large)
            IO.binwrite(io, chunk)
            size
          end)
        end)

      fun.(File.stream!(spooled, @spool_chunk_bytes), size)
    catch
      :too_large -> {:error, :too_large}
    after
      _ = File.rm(spooled)
      SystemsRuntime.Proc.send(watcher, {done_ref, :done})
    end
  end

  defp default_spool_dir do
    Path.join(System.tmp_dir!(), "salix-drive-spool")
  end

  defp claim_default_spool_sweep?(dir, now_ms) do
    case :ets.whereis(@spool_clock_table) do
      :undefined ->
        true

      table ->
        if :ets.insert_new(table, {dir, now_ms}) do
          true
        else
          cutoff = now_ms - @stale_spool_sweep_interval_ms

          :ets.select_replace(table, [
            {{dir, :"$1"}, [{:"=<", :"$1", cutoff}], [{{dir, now_ms}}]}
          ]) == 1
        end
    end
  end

  defp sweep_stale_spools(dir) do
    should_sweep? =
      if dir == default_spool_dir() do
        claim_default_spool_sweep?(dir, SystemsClock.monotonic_time(:millisecond))
      else
        true
      end

    if should_sweep? do
      now = SystemsClock.timestamp(:utc_datetime_usec) |> DateTime.to_unix(:second)

      case File.ls(dir) do
        {:ok, []} ->
          :ok

        {:ok, entries} ->
          window =
            if length(entries) > @stale_spool_scan_limit do
              offset = rem(:erlang.phash2(now), length(entries))
              {head, tail} = Enum.split(entries, offset)
              Enum.take(tail ++ head, @stale_spool_scan_limit)
            else
              entries
            end

          Enum.reduce_while(window, 0, fn name, checked ->
            cond do
              checked >= @stale_spool_sweep_limit ->
                {:halt, checked}

              spool_owner_alive?(name) ->
                {:cont, checked}

              true ->
                path = Path.join(dir, name)

                case File.stat(path, time: :posix) do
                  {:ok, %{type: :regular, mtime: mtime}}
                  when now - mtime > @stale_spool_seconds ->
                    _ = File.rm(path)

                  _ ->
                    :ok
                end

                {:cont, checked + 1}
            end
          end)

          :ok

        {:error, _} ->
          :ok
      end
    else
      :ok
    end
  rescue
    _ -> :ok
  end

  defp spool_owner_alive?(name) do
    case String.split(name, "-") do
      ["p", pid_tag | _] ->
        case String.split(pid_tag, ".") do
          [a, b, c] ->
            try do
              pid = :erlang.list_to_pid(String.to_charlist("<#{a}.#{b}.#{c}>"))
              Process.alive?(pid)
            rescue
              _ -> false
            end

          _ ->
            false
        end

      _ ->
        false
    end
  end

  # Port refusals as the file tools report them: `:not_found` stays an atom
  # for the tools' own "no such file"; everything else becomes a sentence.
  defp refusal({:ok, _} = ok), do: ok
  defp refusal({:ok, _, _} = ok), do: ok
  defp refusal({:error, :not_found}), do: {:error, :not_found}
  defp refusal({:error, :too_large}), do: {:error, :too_large}
  defp refusal({:error, reason}), do: {:error, describe(reason)}

  @doc false
  def describe(:drive_not_configured), do: "the Comma Drive is not available on this deployment"

  def describe(:not_configured),
    do: "this agent's group has no Drive binding; an operator can add one"

  def describe(:unavailable), do: "the Drive binding store is temporarily unavailable; try again"
  def describe(:workspace_not_found), do: "this agent's Workspace has no Comma Drive"
  def describe(:missing_group_id), do: "this agent's Workspace has no Comma Drive"

  def describe(:not_provisioned),
    do: "the Comma Drive is still being set up for this Workspace; try again later"

  def describe(:agent_key_missing),
    do: "the Comma Drive is still being set up for this Workspace; try again later"

  def describe(:auth),
    do: "the Comma Drive refused this agent's credential; ask the Workspace owner"

  def describe(:browse_disabled),
    do: "browsing is turned off for this Workspace's Drive in Synchronicity"

  def describe(:hosting_disabled),
    do:
      "cloud hosting is turned off for this Workspace's Drive, so it cannot be written from here"

  def describe(:no_device_attached),
    do:
      "no Drive replica is attached right now; sign in to Comma on a desktop device so it can publish and sync the Drive"

  def describe(:no_cloud_attached),
    do: "the Drive's hosted replica is not attached right now; try again in a minute"

  def describe(:precondition), do: "the Drive file changed since it was read"
  def describe(:over_budget), do: "the Workspace's Drive storage budget is exhausted"

  def describe({:retryable, :probe_budget_exceeded}),
    do:
      "the Comma Drive has too many online devices attached simultaneously to read safely; try again shortly"

  def describe({:retryable, :offline_probe_budget_exceeded}),
    do:
      "the Comma Drive has too many unsynced offline entries to verify deletions safely; try again shortly"

  def describe({:retryable, _reason}),
    do: "the Comma Drive is temporarily unavailable; try again in a minute"

  def describe({:invalid, {:bad_request, code}}) when is_binary(code),
    do: "the Comma Drive refused the request: #{code}"

  def describe(reason), do: "Comma Drive error: #{inspect(reason)}"
end
