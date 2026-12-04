defmodule CommaWeb.RepoSnapshotProposal do
  @moduledoc """
  The change a sandbox made to a repository snapshot, as the server computes
  it from two files it holds, never from a patch someone wrote: the snapshot's
  tarball (`CommaWeb.CollaborationRepoSnapshots`) and the sandbox's changes in
  the Task's folder, a `changes.tar.gz` with the added and modified files at
  their repository paths and an optional `deleted.txt` with one deleted path per
  line.

  The snapshot tarball must still hash to the `sha256` its metadata names (a
  snapshot imported again at the same moment otherwise pairs one tarball with
  the other's metadata), and the sandbox's `base_sha` must be the snapshot's.
  A change names no absolute path, no `..`, no `.git` folder, no link and no
  device, and stays within 500 files and 20 MiB. Files under
  `.github/workflows/` are refused (`:workflow_files_not_allowed`): a GitHub
  connection has no `workflow` scope.

  `build/2` answers the proposal with its `hash`, a sha256 over the snapshot,
  the source paths and every written file's content hash and every deleted
  path. Whoever opens the pull request sends the hash they previewed, and the
  proposal is built again and compared before anything goes to GitHub, so a
  file changed after the preview is never what lands.
  """

  alias __MODULE__.Tar

  @max_change_files 500
  @max_change_bytes 20 * 1024 * 1024
  @max_change_unpacked 64 * 1024 * 1024
  @max_deleted_bytes 1024 * 1024
  # A GitHub tarball unpacks to more than it weighs: reading it stops here.
  @max_base_unpacked 2 * 1024 * 1024 * 1024
  @max_base_captured 64 * 1024 * 1024
  @max_path_bytes 4096

  @context 3
  # `List.myers_difference/2` costs up to the product of the lines that
  # differ: one file diffs at most 2,000 differing lines (about 0.3 s when
  # all differ), one preview at most 4,000. Past that a file is `truncated`
  # and is not diffed.
  @max_diff_lines 2_000
  @max_preview_diff_lines 4_000
  # Splitting text into lines and building hunks costs memory per line (about
  # 1 KiB), whatever the line: a file of newlines costs the most. Nothing is
  # split before its bytes and lines fit: at most 512 KiB a side, 20,000 lines
  # in both sides of a file (counted without splitting), and 2 MiB split in
  # one preview.
  @max_split_side_bytes 512 * 1024
  @max_split_lines 20_000
  @max_preview_split_bytes 2 * 1024 * 1024
  @max_file_patch_bytes 256 * 1024
  @max_patch_bytes 2 * 1024 * 1024

  @sha ~r/\A[0-9a-f]{40}\z/

  @doc "Most files one change writes."
  def max_change_files, do: @max_change_files

  @doc """
  The proposal from `source`: `%{tarball, meta, slug, changes_path,
  deleted_path, base_sha}`, read from Agent `worker`'s workspace.

  `{:ok, %{hash, files}}`, each file `%{path, status, mode, content, base,
  base_mode}` with `status` `"added"`, `"modified"` or `"deleted"`. Errors:
  `{:conflict, "base_sha_mismatch" | "snapshot_changed"}`, `:changes_not_found`,
  `:changes_too_large` (more than 500 files written and deleted),
  `{:invalid_changes, message}`, `:workflow_files_not_allowed` and
  `:no_changes`.
  """
  def build(worker, source) do
    with :ok <- same_base(source),
         {:ok, written} <- read_changes(worker, source.changes_path),
         {:ok, deleted} <- read_deleted(worker, source.deleted_path),
         :ok <- disjoint(written, deleted),
         wanted = MapSet.new(Map.keys(written) ++ deleted ++ ancestors(Map.keys(written))),
         {:ok, base} <- read_base(worker, source.tarball, source.meta, wanted),
         :ok <- no_file_ancestors(written, deleted, base),
         {:ok, files} <- classify(written, deleted, base),
         :ok <- no_workflows(files) do
      cond do
        files == [] -> {:error, :no_changes}
        length(files) > @max_change_files -> {:error, :changes_too_large}
        true -> {:ok, %{hash: hash(source, files), files: files}}
      end
    end
  end

  @doc "The files GitHub writes: `%{write: [{path, content, mode}], delete: [{path, mode}]}`."
  def tree_changes(%{files: files}) do
    %{
      write: for(%{status: s} = f <- files, s != "deleted", do: {f.path, f.content, f.mode}),
      delete: for(%{status: "deleted"} = f <- files, do: {f.path, f.base_mode})
    }
  end

  @doc """
  What a person reviews: each file's status, its added and removed line
  counts and a unified diff against the snapshot (`patch`), or `binary: true`
  for a file that is not text, and `truncated: true` where the diff was cut.
  """
  def preview(%{hash: hash, files: files}) do
    {rows, _budget} =
      Enum.map_reduce(
        files,
        {@max_patch_bytes, @max_preview_diff_lines, @max_preview_split_bytes},
        &file_preview/2
      )

    %{"proposal_sha256" => hash, "files" => rows, "ci_secrets_notice" => true}
  end

  # --- Sources

  defp same_base(%{base_sha: base, meta: %{"base_sha" => base}}) when is_binary(base) do
    if Regex.match?(@sha, base), do: :ok, else: {:error, {:conflict, "base_sha_mismatch"}}
  end

  defp same_base(_source), do: {:error, {:conflict, "base_sha_mismatch"}}

  defp read_changes(worker, path) do
    visit = fn entry ->
      case entry.type do
        :dir ->
          case change_path(entry.path, :dir) do
            {:ok, _path} -> :skip
            error -> error
          end

        :file ->
          with {:ok, _path} <- change_path(entry.path, :file), do: :capture

        _link_or_device ->
          {:error, {:invalid_changes, "#{printable(entry.path)} is not a regular file"}}
      end
    end

    with {:ok, stream} <- open(worker, path, :changes_not_found),
         {:ok, entries, _sha} <-
           unpack(stream, visit,
             unpacked: @max_change_unpacked,
             captured: @max_change_bytes,
             too_large: :changes_too_large
           ) do
      Enum.reduce_while(entries, {:ok, %{}}, fn entry, {:ok, acc} ->
        {:ok, path} = change_path(entry.path, :file)

        cond do
          Map.has_key?(acc, path) ->
            {:halt, {:error, {:invalid_changes, "#{printable(path)} is in the changes twice"}}}

          map_size(acc) >= @max_change_files ->
            {:halt, {:error, :changes_too_large}}

          true ->
            {:cont, {:ok, Map.put(acc, path, %{content: entry.content, mode: file_mode(entry)})}}
        end
      end)
    end
  end

  defp read_deleted(_worker, nil), do: {:ok, []}

  defp read_deleted(worker, path) do
    with {:ok, stream} <- open(worker, path, :changes_not_found),
         {:ok, body} <- read_all(stream, @max_deleted_bytes) do
      body
      |> String.split("\n")
      |> Enum.map(&String.trim_trailing(&1, "\r"))
      |> Enum.reject(&(String.trim(&1) == ""))
      |> Enum.reduce_while({:ok, []}, fn line, {:ok, acc} ->
        case change_path(line, :file) do
          {:ok, _path} when length(acc) >= @max_change_files ->
            {:halt, {:error, :changes_too_large}}

          {:ok, path} ->
            {:cont, {:ok, [path | acc]}}

          error ->
            {:halt, error}
        end
      end)
      |> case do
        {:ok, paths} -> {:ok, paths |> Enum.reverse() |> Enum.uniq()}
        error -> error
      end
    end
  end

  defp disjoint(written, deleted) do
    case Enum.find(deleted, &Map.has_key?(written, &1)) do
      nil -> :ok
      path -> {:error, {:invalid_changes, "#{printable(path)} is both written and deleted"}}
    end
  end

  # The snapshot's entries at the wanted paths, its one top-level folder
  # stripped, from one read that also hashes the tarball.
  defp read_base(worker, tarball, meta, wanted) do
    visit = fn entry ->
      case strip_top(entry.path) do
        {:ok, path} -> if MapSet.member?(wanted, path), do: :capture, else: :skip
        :none -> :skip
      end
    end

    with {:ok, stream} <- open(worker, tarball, :not_found),
         {:ok, entries, sha} <-
           unpack(stream, visit,
             hash: true,
             unpacked: @max_base_unpacked,
             captured: @max_base_captured,
             too_large: :changes_too_large
           ) do
      if is_binary(meta["sha256"]) and String.downcase(meta["sha256"]) == sha do
        {:ok, Map.new(entries, fn entry -> {elem(strip_top(entry.path), 1), entry} end)}
      else
        {:error, {:conflict, "snapshot_changed"}}
      end
    end
  end

  defp strip_top(path) do
    case String.split(path, "/", parts: 2) do
      [_top, rest] ->
        case String.trim_trailing(rest, "/") do
          "" -> :none
          rest -> {:ok, rest}
        end

      _top_only ->
        :none
    end
  end

  defp open(worker, path, missing) do
    case SalixAgent.Workspace.stream(worker, path) do
      {:ok, stream, _size} -> {:ok, stream}
      {:error, :not_found} -> {:error, missing}
      {:error, _reason} = error -> error
    end
  end

  defp read_all(stream, max) do
    Enum.reduce_while(stream, {:ok, []}, fn chunk, {:ok, acc} ->
      acc = [acc, chunk]

      if IO.iodata_length(acc) > max,
        do: {:halt, {:error, :changes_too_large}},
        else: {:cont, {:ok, acc}}
    end)
    |> case do
      {:ok, acc} -> {:ok, IO.iodata_to_binary(acc)}
      error -> error
    end
  rescue
    _error -> {:error, :unavailable}
  end

  # --- Classification

  defp classify(written, deleted, base) do
    written_files =
      Enum.reduce_while(Enum.sort(written), {:ok, []}, fn {path, change}, {:ok, acc} ->
        case Map.get(base, path) do
          nil ->
            {:cont, {:ok, [file(path, "added", change, nil) | acc]}}

          %{type: :dir} ->
            {:halt,
             {:error, {:invalid_changes, "#{printable(path)} is a folder in the snapshot"}}}

          entry ->
            old = base_file(entry)

            if old.content == change.content and old.mode == change.mode,
              do: {:cont, {:ok, acc}},
              else: {:cont, {:ok, [file(path, "modified", change, old) | acc]}}
        end
      end)

    deleted_files =
      Enum.reduce_while(Enum.sort(deleted), {:ok, []}, fn path, {:ok, acc} ->
        case Map.get(base, path) do
          %{type: type} = entry when type in [:file, :symlink] ->
            old = base_file(entry)

            {:cont,
             {:ok,
              [
                %{
                  path: path,
                  status: "deleted",
                  mode: nil,
                  content: nil,
                  base: old.content,
                  base_mode: old.mode
                }
                | acc
              ]}}

          _other ->
            {:halt,
             {:error, {:invalid_changes, "#{printable(path)} is not a file in the snapshot"}}}
        end
      end)

    with {:ok, written_files} <- written_files,
         {:ok, deleted_files} <- deleted_files do
      {:ok, Enum.sort_by(written_files ++ deleted_files, & &1.path)}
    end
  end

  # Every folder above each path: `a/b/c` has `a` and `a/b`.
  defp ancestors(paths) do
    for path <- paths,
        segments = String.split(path, "/"),
        n <- 1..(length(segments) - 1)//1,
        uniq: true,
        do: segments |> Enum.take(n) |> Enum.join("/")
  end

  # A file written under what the snapshot holds as a file or a link (and the
  # change does not delete) would make GitHub's tree replace it silently.
  defp no_file_ancestors(written, deleted, base) do
    deleted = MapSet.new(deleted)

    Enum.find_value(Map.keys(written) |> Enum.sort(), :ok, fn path ->
      Enum.find_value(ancestors([path]), fn folder ->
        case Map.get(base, folder) do
          %{type: type} when type != :dir ->
            if MapSet.member?(deleted, folder),
              do: nil,
              else:
                {:error,
                 {:invalid_changes,
                  "#{printable(path)} is under #{printable(folder)}, a file in the snapshot"}}

          _other ->
            nil
        end
      end)
    end)
  end

  defp file(path, status, change, old) do
    %{
      path: path,
      status: status,
      mode: change.mode,
      content: change.content,
      base: old && old.content,
      base_mode: old && old.mode
    }
  end

  defp base_file(%{type: :symlink, link: link}), do: %{content: link, mode: "120000"}
  defp base_file(entry), do: %{content: entry.content, mode: file_mode(entry)}

  defp file_mode(%{mode: mode}) when is_integer(mode),
    do: if(Bitwise.band(mode, 0o111) != 0, do: "100755", else: "100644")

  defp file_mode(_entry), do: "100644"

  defp no_workflows(files) do
    if Enum.any?(files, &workflow?(&1.path)),
      do: {:error, :workflow_files_not_allowed},
      else: :ok
  end

  defp workflow?(path), do: String.starts_with?(String.downcase(path), ".github/workflows/")

  # A path in the repository, relative to its root: `./` in front is dropped.
  defp change_path(raw, kind) when is_binary(raw) do
    path = drop_dot_slash(raw)
    path = if kind == :dir, do: String.trim_trailing(path, "/"), else: path
    segments = String.split(path, "/")

    cond do
      kind == :dir and path in ["", "."] ->
        {:ok, ""}

      byte_size(path) > @max_path_bytes or not String.valid?(path) or
          String.match?(path, ~r/[\x00-\x1f\x7f\\]/) ->
        invalid(raw, "is not a repository path")

      String.starts_with?(path, "/") ->
        invalid(raw, "is an absolute path")

      Enum.any?(segments, &(&1 in ["", ".", ".."])) ->
        invalid(raw, "leaves the repository")

      Enum.any?(segments, &(String.downcase(&1) == ".git")) ->
        invalid(raw, "is in a .git folder")

      true ->
        {:ok, path}
    end
  end

  defp change_path(_raw, _kind), do: {:error, {:invalid_changes, "a path is not text"}}

  defp invalid(raw, why), do: {:error, {:invalid_changes, "#{printable(raw)} #{why}"}}

  defp drop_dot_slash("./" <> rest), do: drop_dot_slash(rest)
  defp drop_dot_slash(path), do: path

  defp printable(path) when is_binary(path) do
    path = if String.valid?(path), do: path, else: inspect(path)
    path |> String.replace(~r/[\x00-\x1f\x7f]/, "?") |> String.slice(0, 200)
  end

  # --- Hash

  # Paths hold no newline (`change_path/2`), so each line names one fact.
  defp hash(source, files) do
    lines =
      [
        "comma.repo-snapshot-proposal.v1",
        source.slug,
        to_string(source.meta["ref"]),
        source.base_sha,
        source.changes_path,
        source.deleted_path || ""
      ] ++
        Enum.map(files, fn
          %{status: "deleted", path: path} -> "D " <> path
          %{path: path, mode: mode, content: content} -> "W #{mode} #{sha256(content)} #{path}"
        end)

    sha256(Enum.map(lines, &[&1, "\n"]))
  end

  defp sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  # --- Unpacking

  # Streams a gzipped tar through `Tar`, hashing what it reads when asked.
  defp unpack(stream, visit, opts) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, 31)
      hash = if opts[:hash], do: :crypto.hash_init(:sha256)
      init = %{tar: Tar.new(visit, opts[:captured]), out: 0, hash: hash, done: false}

      stream
      |> Enum.reduce_while({:ok, init}, fn chunk, {:ok, st} ->
        st = if st.hash, do: %{st | hash: :crypto.hash_update(st.hash, chunk)}, else: st

        case inflate(z, chunk, st, opts[:unpacked]) do
          {:ok, st} -> {:cont, {:ok, st}}
          error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, %{done: true} = st} ->
          with {:ok, entries} <- Tar.finish(st.tar) do
            sha = if st.hash, do: :crypto.hash_final(st.hash) |> Base.encode16(case: :lower)
            {:ok, entries, sha}
          end

        {:ok, _unfinished} ->
          {:error, {:invalid_changes, "an archive ends early"}}

        {:error, :too_large} ->
          {:error, opts[:too_large]}

        error ->
          error
      end
    rescue
      ErlangError -> {:error, {:invalid_changes, "an archive is not a gzipped tar"}}
    after
      :zlib.close(z)
    end
  end

  # What follows the gzip stream is ignored, and still hashed.
  defp inflate(_z, _input, %{done: true} = st, _max), do: {:ok, st}

  defp inflate(z, input, st, max) do
    {status, data} =
      case :zlib.safeInflate(z, input) do
        {:continue, data} -> {:continue, data}
        {:finished, data} -> {:finished, data}
      end

    size = IO.iodata_length(data)
    out = st.out + size

    cond do
      out > max ->
        {:error, :too_large}

      true ->
        with {:ok, tar} <- Tar.feed(st.tar, IO.iodata_to_binary(data)) do
          st = %{st | tar: tar, out: out}

          cond do
            status == :finished -> {:ok, %{st | done: true}}
            size == 0 and input == [] -> {:ok, st}
            true -> inflate(z, [], st, max)
          end
        end
    end
  end

  # --- Preview

  defp file_preview(file, {patch_budget, line_budget, split_budget} = budget) do
    row = %{
      "path" => file.path,
      "status" => file.status,
      "mode" => file.mode,
      "base_mode" => file.base_mode
    }

    old = file.base || ""
    new = file.content || ""

    truncated =
      Map.merge(row, %{
        "binary" => false,
        "additions" => nil,
        "deletions" => nil,
        "patch" => nil,
        "truncated" => true
      })

    # A side shown whole (the other is empty) is at most what its patch may hold.
    side_max =
      if old == "" or new == "",
        do: min(@max_file_patch_bytes, patch_budget),
        else: @max_split_side_bytes

    split = byte_size(old) + byte_size(new)

    cond do
      binary?(old) or binary?(new) ->
        {Map.merge(row, %{"binary" => true, "additions" => nil, "deletions" => nil}), budget}

      # Nothing more fits: no diff is computed only to be cut.
      patch_budget == 0 ->
        {truncated, budget}

      # Checked before any line is split.
      byte_size(old) > side_max or byte_size(new) > side_max or split > split_budget or
          newlines(old) + newlines(new) > @max_split_lines ->
        {truncated, budget}

      true ->
        case diff(old, new, min(@max_diff_lines, line_budget)) do
          {:ok, patch, adds, dels, used} ->
            {patch, cut?} = cut(patch, min(@max_file_patch_bytes, patch_budget))

            {Map.merge(row, %{
               "binary" => false,
               "additions" => adds,
               "deletions" => dels,
               "patch" => patch,
               "truncated" => cut?
             }),
             {max(patch_budget - byte_size(patch), 0), line_budget - used, split_budget - split}}

          :too_large ->
            {truncated, {patch_budget, line_budget, split_budget - split}}
        end
    end
  end

  defp newlines(text), do: for(<<byte <- text>>, byte == ?\n, reduce: 0, do: (n -> n + 1))

  defp binary?(text),
    do: not String.valid?(text) or :binary.match(text, <<0>>) != :nomatch

  defp cut(patch, max) when byte_size(patch) <= max, do: {patch, false}

  defp cut(patch, max) do
    # At a line's end, so no line or character is cut in two.
    head = binary_part(patch, 0, max)

    case :binary.matches(head, "\n") do
      [] -> {"", true}
      matches -> {binary_part(head, 0, elem(List.last(matches), 0) + 1), true}
    end
  end

  # A unified diff with #{@context} lines of context, each line with its own
  # end, so a missing newline at the end shows as git shows it.
  # Lines the two sides share at both ends are kept out of the diff, so its
  # cost and `max_lines` count only the lines in between.
  defp diff(old, new, max_lines) do
    {head, a, b} = common_prefix(lines(old), lines(new), [])
    {tail, a, b} = common_prefix(Enum.reverse(a), Enum.reverse(b), [])
    a = Enum.reverse(a)
    b = Enum.reverse(b)
    # One side empty (a new or deleted file, a pure insertion or deletion)
    # needs no Myers and spends none of its budget.
    used = if a == [] or b == [], do: 0, else: length(a) + length(b)

    if used > max_lines do
      :too_large
    else
      middle =
        cond do
          a == [] ->
            Enum.map(b, &{:ins, &1})

          b == [] ->
            Enum.map(a, &{:del, &1})

          true ->
            a
            |> List.myers_difference(b)
            |> Enum.flat_map(fn {op, items} -> Enum.map(items, &{op, &1}) end)
        end

      ops =
        Enum.map(head, &{:eq, &1}) ++ middle ++ Enum.map(Enum.reverse(tail), &{:eq, &1})

      adds = Enum.count(middle, &(elem(&1, 0) == :ins))
      dels = Enum.count(middle, &(elem(&1, 0) == :del))
      {:ok, hunks(ops), adds, dels, used}
    end
  end

  # The shared front of two lists, in order, and what is left of each.
  defp common_prefix([x | a], [x | b], acc), do: common_prefix(a, b, [x | acc])
  defp common_prefix(a, b, acc), do: {Enum.reverse(acc), a, b}

  defp lines(""), do: []
  defp lines(text), do: Regex.split(~r/(?<=\n)/, text, trim: true)

  defp hunks(ops) do
    indexed = Enum.with_index(ops)
    changed = for {{op, _}, i} <- indexed, op != :eq, do: i
    last = length(ops) - 1

    ranges =
      Enum.reduce(changed, [], fn i, acc ->
        from = max(i - @context, 0)
        to = min(i + @context, last)

        case acc do
          [{f, t} | rest] when from <= t + 1 -> [{f, max(t, to)} | rest]
          _ -> [{from, to} | acc]
        end
      end)
      |> Enum.reverse()

    # Old and new line numbers before each op.
    {positions, _} =
      Enum.map_reduce(ops, {0, 0}, fn {op, _}, {o, n} = at ->
        next =
          case op do
            :eq -> {o + 1, n + 1}
            :del -> {o + 1, n}
            :ins -> {o, n + 1}
          end

        {at, next}
      end)

    positions = List.to_tuple(positions)
    ops = List.to_tuple(ops)

    Enum.map_join(ranges, "", fn {from, to} ->
      slice = for i <- from..to, do: elem(ops, i)
      {o, n} = elem(positions, from)
      old_count = Enum.count(slice, &(elem(&1, 0) != :ins))
      new_count = Enum.count(slice, &(elem(&1, 0) != :del))

      header =
        "@@ -#{start(o, old_count)},#{old_count} +#{start(n, new_count)},#{new_count} @@\n"

      body =
        Enum.map_join(slice, "", fn {op, line} ->
          prefix =
            case op do
              :eq -> " "
              :del -> "-"
              :ins -> "+"
            end

          if String.ends_with?(line, "\n"),
            do: prefix <> line,
            else: prefix <> line <> "\n\\ No newline at end of file\n"
        end)

      header <> body
    end)
  end

  defp start(before, 0), do: before
  defp start(before, _count), do: before + 1

  defmodule Tar do
    @moduledoc false
    # A forward-only tar reader fed a chunk at a time: ustar, pax (`x`, `g`)
    # and GNU long names (`L`, `K`). `visit.(entry)` answers `:capture` to keep
    # an entry's content, `:skip`, or `{:error, reason}`; skipped content is
    # never held.

    @block 512
    @meta_max 1024 * 1024

    def new(visit, cap),
      do: %{
        buf: "",
        mode: :header,
        pax: %{},
        long: %{},
        entries: [],
        visit: visit,
        captured: 0,
        cap: cap,
        ended: false
      }

    def feed(%{ended: true} = st, _bytes), do: {:ok, st}
    def feed(st, bytes), do: step(%{st | buf: st.buf <> bytes})

    def finish(%{ended: true} = st), do: {:ok, Enum.reverse(st.entries)}

    def finish(%{mode: :header, buf: ""} = st), do: {:ok, Enum.reverse(st.entries)}

    def finish(_st), do: {:error, {:invalid_changes, "an archive ends inside an entry"}}

    defp step(%{mode: :header, buf: <<block::binary-size(@block), rest::binary>>} = st) do
      if block == <<0::size(@block * 8)>> do
        {:ok, %{st | ended: true, buf: ""}}
      else
        with {:ok, header} <- header(block), do: start(%{st | buf: rest}, header)
      end
    end

    defp step(%{mode: :header} = st), do: {:ok, st}

    defp step(%{mode: {:data, entry, left, pad, acc}, buf: buf} = st) when left > 0 do
      take = min(left, byte_size(buf))
      chunk = binary_part(buf, 0, take)
      rest = binary_part(buf, take, byte_size(buf) - take)

      with {:ok, acc, st} <- keep(entry, acc, chunk, st) do
        st = %{st | buf: rest, mode: {:data, entry, left - take, pad, acc}}
        if take == 0, do: {:ok, st}, else: step(st)
      end
    end

    defp step(%{mode: {:data, entry, 0, pad, acc}, buf: buf} = st) when pad > 0 do
      take = min(pad, byte_size(buf))
      rest = binary_part(buf, take, byte_size(buf) - take)
      st = %{st | buf: rest, mode: {:data, entry, 0, pad - take, acc}}
      if take == 0, do: {:ok, st}, else: step(st)
    end

    defp step(%{mode: {:data, entry, 0, 0, acc}} = st) do
      with {:ok, st} <- done(entry, acc, %{st | mode: :header}), do: step(st)
    end

    defp keep({:skip, _}, acc, _chunk, st), do: {:ok, acc, st}

    defp keep({:meta, _} = _entry, acc, chunk, st) do
      if IO.iodata_length(acc) + byte_size(chunk) > @meta_max,
        do: {:error, {:invalid_changes, "an archive's header is too large"}},
        else: {:ok, [acc, chunk], st}
    end

    defp keep({:capture, _}, acc, chunk, st) do
      captured = st.captured + byte_size(chunk)

      if captured > st.cap,
        do: {:error, :too_large},
        else: {:ok, [acc, chunk], %{st | captured: captured}}
    end

    defp done({:meta, "x"}, acc, st) do
      with {:ok, pax} <- pax(IO.iodata_to_binary(acc), %{}), do: {:ok, %{st | pax: pax}}
    end

    defp done({:meta, "L"}, acc, st),
      do: {:ok, %{st | long: Map.put(st.long, "path", cstr(IO.iodata_to_binary(acc)))}}

    defp done({:meta, "K"}, acc, st),
      do: {:ok, %{st | long: Map.put(st.long, "linkpath", cstr(IO.iodata_to_binary(acc)))}}

    defp done({:capture, entry}, acc, st),
      do:
        {:ok, %{st | entries: [Map.put(entry, :content, IO.iodata_to_binary(acc)) | st.entries]}}

    defp done({_kind, _entry}, _acc, st), do: {:ok, st}

    defp start(st, %{type: type} = h) when type in ["x", "L", "K"] do
      data(st, {:meta, type}, h.size)
    end

    # A global pax header (GitHub's names the commit) sets nothing read here.
    defp start(st, %{type: "g"} = h), do: data(st, {:skip, nil}, h.size)

    defp start(st, h) do
      size =
        case Integer.parse(st.pax["size"] || "") do
          {n, ""} when n >= 0 -> n
          _ -> h.size
        end

      entry = %{
        path: st.pax["path"] || st.long["path"] || h.name,
        link: st.pax["linkpath"] || st.long["linkpath"] || h.link,
        type: kind(h.type),
        mode: h.mode
      }

      st = %{st | pax: %{}, long: %{}}

      case st.visit.(entry) do
        :capture when entry.type == :symlink ->
          data(%{st | entries: [Map.put(entry, :content, "") | st.entries]}, {:skip, nil}, size)

        :capture when entry.type == :file ->
          data(st, {:capture, entry}, size)

        :capture ->
          data(%{st | entries: [Map.put(entry, :content, "") | st.entries]}, {:skip, nil}, size)

        :skip ->
          data(st, {:skip, nil}, size)

        {:error, _reason} = error ->
          error
      end
    end

    defp data(st, entry, size) do
      pad = rem(@block - rem(size, @block), @block)
      step(%{st | mode: {:data, entry, size, pad, []}})
    end

    defp kind(type) when type in ["0", <<0>>, "7"], do: :file
    defp kind("5"), do: :dir
    defp kind("2"), do: :symlink
    defp kind("1"), do: :hardlink
    defp kind(_type), do: :other

    defp header(
           <<name::binary-100, mode::binary-8, _uid::binary-8, _gid::binary-8, size::binary-12,
             _mtime::binary-12, sum::binary-8, type::binary-1, link::binary-100, magic::binary-6,
             _version::binary-2, _names::binary-64, _dev::binary-16, prefix::binary-155,
             _rest::binary-12>> = block
         ) do
      with {:ok, sum} <- octal(sum),
           true <- checksum(block) == sum,
           {:ok, size} <- number(size),
           {:ok, mode} <- octal(mode) do
        name = cstr(name)

        name =
          case {magic, cstr(prefix)} do
            {"ustar" <> _, prefix} when prefix != "" -> prefix <> "/" <> name
            _ -> name
          end

        {:ok, %{name: name, mode: mode, size: size, type: type, link: cstr(link)}}
      else
        _ -> {:error, {:invalid_changes, "an archive is not a tar"}}
      end
    end

    defp checksum(block) do
      <<head::binary-148, _sum::binary-8, tail::binary>> = block
      sum = fn bin -> for <<b <- bin>>, reduce: 0, do: (acc -> acc + b) end
      sum.(head) + 8 * ?\s + sum.(tail)
    end

    # Base-256 for sizes past 8 GiB, as GNU tar writes them.
    defp number(<<1::1, _::7, _::binary>> = field) do
      bits = byte_size(field) * 8 - 1
      <<_::1, n::size(^bits)>> = field
      {:ok, n}
    end

    defp number(field), do: octal(field)

    defp octal(field) do
      case field |> cstr() |> String.trim() do
        "" ->
          {:ok, 0}

        digits ->
          # Digits only: no sign, so no negative size.
          if Regex.match?(~r/\A[0-7]+\z/, digits),
            do: {:ok, String.to_integer(digits, 8)},
            else: :error
      end
    end

    defp cstr(field) do
      case :binary.split(field, <<0>>) do
        [head | _] -> head
      end
    end

    # `<length> <key>=<value>\n` records.
    defp pax("", acc), do: {:ok, acc}

    defp pax(data, acc) do
      with [len, _] <- :binary.split(data, " "),
           {n, ""} <- Integer.parse(len),
           true <- n > byte_size(len) + 1 and n <= byte_size(data),
           record = binary_part(data, 0, n),
           rest = binary_part(data, n, byte_size(data) - n),
           skip = byte_size(len) + 1,
           kv = binary_part(record, skip, n - skip),
           [key, value] <- :binary.split(String.trim_trailing(kv, "\n"), "=") do
        pax(rest, Map.put(acc, key, value))
      else
        _ -> {:error, {:invalid_changes, "an archive's pax header is not readable"}}
      end
    end
  end
end
