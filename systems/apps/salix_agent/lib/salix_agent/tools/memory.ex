defmodule SalixAgent.Tools.Memory do
  @moduledoc """
  Willow's durable-memory file tools (`internal/agent/memory_tools.go`, path
  rules from `internal/memory/paths.go` and
  `internal/agent/memory_preload.go`): `memory.get`, `memory.search`,
  `memory.write` — canonical Salix tool names,
  descriptions, input schemas, line-numbered `%6d→` formatting, search-snippet
  shape, allowed-write-path table, and the today-only-append rule.

  Salix additionally exposes the Router-only `memory.ask_worker` consultation
  tool. It searches historical Task Conversations and asks matching Worker
  Sessions without changing the memory-file contract described above.

  All four are router-role registry tools. Entries are schema-carrying tuples
  with `roles: ["router"]` metadata. Role metadata is system policy for
  disclosure materialization and is not shown to the agent.

  Backed by the agent workspace (`SalixAgent.AgentWorkspace`): reads go through
  the agent-level workspace manifest; writes return workspace events that the
  runtime commits through the workspace operation API before the session-local
  tool result is recorded.

  Intentional divergences from willow:

    * Required-argument wording: missing/blank `path` / `query` / `content`
      raise `"'<field>' is required"` (the Salix extra-tool contract) instead
      of willow's `"memory path is required"` / `"MemorySearch requires a
      query"`. All other error strings are willow's verbatim.
    * Willow's schema marks `content` required but its server never rejects an
      empty string; Salix enforces the schema (required ⇔ handler rejects, the
      `SalixAgent.Tools.Schemas` contract), so a blank `content` raises.
    * `MemorySearch` pre-filtered candidate files with SQL `LIKE` on the
      agent-DB `vfs_entries` table; Salix has no per-agent SQLite — it scans
      `/memory/**/*.md` manifest entries from one manifest read, reading the
      bodies concurrently through a node-local cache (`SalixAgent.MemoryBodies`).
      Files it cannot read before its deadline are counted, not hidden:
      `complete` is false and `unread_files` says how many.
      Willow matched the whole query as one case-insensitive substring per
      line. Salix splits the query on whitespace and matches each term on its
      own: a line matches when it holds any term, and lines that hold more
      terms rank first (path-ascending, then line-ascending among equals). A
      one-word query behaves as in willow. The context snippet (previous..next
      line), limit clamp 1..50 default 10, and `truncated` (a matching line
      exists beyond the limit) are willow's.
    * Willow wrapped append's read-modify-write in `sqltx.RetryTx` so two
      concurrent appends never lose data. Salix tools read a fixed `state`
      snapshot and return events: two `MemoryWrite` appends in the SAME tool
      batch both read the same snapshot and the later `vfs_write` wins.
      Cross-round appends are safe (state is re-folded between rounds).
    * Willow's `vfs.WriteFileWithProvenance` stamped the writing message id
      onto the VFS row; the Salix manifest has no provenance column, so the
      provenance argument has no equivalent and is dropped.
    * `/memory/scoped/<name>.md` is a Salix path family willow has no
      equivalent of: one note per topic, kept apart from the semantic files.
      The unsupported-path guidance therefore names it, which is the one
      place that string diverges from willow's.
    * "Today" is the node's local date (willow `memorySnapshotNow().Local()`);
      Salix uses `:calendar.local_time/0`. No test-override seam is kept —
      `today_episode_path/0` is public for tests instead.
  """

  alias SalixAgent.{AgentWorkspace, MemoryBodies, StorageAuthorization}

  @get_tool_name "memory.get"
  @search_tool_name "memory.search"
  @write_tool_name "memory.write"
  @ask_worker_tool_name "memory.ask_worker"

  @semantic_agent_path "/memory/semantic/agent.md"
  @semantic_user_path "/memory/semantic/user.md"
  @semantic_people_path "/memory/semantic/people.md"
  @semantic_glossary_path "/memory/semantic/glossary.md"
  @environments_dir "/memory/semantic/environments/"
  @scoped_dir "/memory/scoped/"
  @normal_auto_wait_seconds SalixAgent.Tools.AsyncPolicy.normal_tool_auto_wait_seconds()
  @router_role_opts [roles: ["router"]]
  @ask_worker_opts [roles: ["router"], safety: "read"]

  @get_schema %{
    "type" => "object",
    "properties" => %{
      "path" => %{
        "type" => "string",
        "description" => "Absolute /memory path to read."
      },
      "start_line" => %{
        "type" => "integer",
        "description" => "Optional 1-indexed starting line."
      },
      "num_lines" => %{
        "type" => "integer",
        "description" => "Optional maximum number of lines to return."
      }
    },
    "required" => ["path"]
  }

  @search_schema %{
    "type" => "object",
    "properties" => %{
      "query" => %{
        "type" => "string",
        "description" =>
          "Case-insensitive keywords to search for in /memory markdown files, separated by spaces. A line matches when it contains any keyword; lines with more keywords rank first."
      },
      "limit" => %{
        "type" => "integer",
        "description" => "Maximum number of matches to return. Defaults to 10."
      }
    },
    "required" => ["query"]
  }

  @write_schema %{
    "type" => "object",
    "properties" => %{
      "path" => %{
        "type" => "string",
        "description" => "Absolute /memory path to update."
      },
      "content" => %{
        "type" => "string",
        "description" => "Markdown content to write or append."
      },
      "mode" => %{
        "type" => "string",
        "enum" => ["write", "append"],
        "description" =>
          "\"write\" replaces the file. \"append\" adds to the end and is intended for today's daily memory file."
      }
    },
    "required" => ["path", "content"]
  }

  @ask_worker_schema %{
    "type" => "object",
    "properties" => %{
      "keywords" => %{
        "type" => "string",
        "description" =>
          "Natural-language keywords used to search historical Task Conversations. Required only when conversation_refs is empty; ignored in direct-reference mode."
      },
      "question" => %{
        "type" => "string",
        "description" => "The natural-language question to ask every matching Worker Session."
      },
      "conversation_refs" => %{
        "type" => "array",
        "description" =>
          "Optional known Task Conversation references. When non-empty, resolve only these refs and skip keyword search.",
        "items" => %{
          "type" => "object",
          "properties" => %{
            "conversation_id" => %{
              "type" => "string",
              "description" => "Authoritative Task Conversation id."
            },
            "message_id" => %{
              "type" => "string",
              "description" => "Optional matching Message id within that Conversation."
            }
          },
          "required" => ["conversation_id"]
        }
      }
    },
    "required" => ["question"]
  }

  @doc """
  The memory tools as schema-carrying router-role registry entries.
  """
  @spec entries() :: [
          {String.t(), String.t(), map(), (map(), map() -> term()), pos_integer(), keyword()}
        ]
  def entries do
    [
      {@get_tool_name, "Read a specific /memory file before making targeted memory updates.",
       @get_schema, &__MODULE__.memory_get/2, @normal_auto_wait_seconds, @router_role_opts},
      {@search_tool_name,
       "Search markdown files under /memory when you do not know which memory file has relevant context. " <>
         "When complete is false, unread_files files could not be read in time: a missing match then does not prove the memory is absent; search again or read the file with memory.get.",
       @search_schema, &__MODULE__.memory_search/2, @normal_auto_wait_seconds, @router_role_opts},
      {@write_tool_name,
       "Update durable memory only for state that must be written during the live session: explicit remember requests, long-lived preferences, or handoff/wait state. " <>
         "#{@semantic_glossary_path} spells names in meeting transcripts and notes: one item per line, " <>
         "`- heard form / other heard form → Correct form`, or `- → Correct form` for a name with no known misheard form. " <>
         "Add an entry whenever a person corrects a name, product or term. " <>
         "Comma adds entries daily between `<!-- comma:glossary` markers: keep the markers, and change or remove an entry there when a person asks.",
       @write_schema, &__MODULE__.memory_write/2, @normal_auto_wait_seconds, @router_role_opts},
      {@ask_worker_tool_name,
       "Search historical Task Conversations and ask the matching Worker Sessions what they remember.",
       @ask_worker_schema, &__MODULE__.memory_ask_worker/2, @normal_auto_wait_seconds,
       @ask_worker_opts}
    ]
  end

  @doc false
  def memory_ask_worker(args, ctx) do
    question = args |> required_arg("question") |> String.trim()
    conversation_refs = args["conversation_refs"] || args[:conversation_refs] || []
    keywords = args |> arg("keywords") |> String.trim()

    if conversation_refs == [] and keywords == "" do
      raise "'keywords' is required when conversation_refs is empty"
    end

    keywords
    |> SalixAgent.MemoryConsultation.ask(question, conversation_refs, ctx)
    |> Jason.encode!()
  end

  # ---- MemoryGet ----

  @doc false
  def memory_get(args, ctx) do
    path = args |> required_arg("path") |> normalize_read_path()

    case AgentWorkspace.read(ctx.agent_id, path) do
      {:error, :not_found} ->
        Jason.encode!(%{"path" => path, "exists" => false})

      {:ok, content} ->
        path |> read_result(content, args) |> Jason.encode!()

      {:error, reason} ->
        raise "read failed: #{inspect(reason)}"
    end
  end

  @doc """
  Reads one memory file for an already-authorized cross-agent caller.
  This is not a registry tool. The caller owns authorization and owner selection.
  """
  def read_workspace_file(owner_id, args) do
    with {:ok, path} <- workspace_read_path(args) do
      case AgentWorkspace.entry(owner_id, path) do
        {:ok, entry} ->
          with {:ok, content} <- SalixStore.Blob.get(owner_id, entry["ref"]) do
            {:ok, read_result(path, content, args)}
          end

        {:error, :not_found} ->
          {:ok, %{"path" => path, "exists" => false}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp workspace_read_path(args) do
    {:ok, args |> required_arg("path") |> normalize_read_path()}
  rescue
    RuntimeError -> {:error, :invalid_memory_read}
  end

  defp read_result(path, content, args) do
    {formatted, start_line, end_line, total_lines} =
      format_read_content(content, int_arg(args, "start_line"), int_arg(args, "num_lines"))

    %{
      "path" => path,
      "exists" => true,
      "start_line" => start_line,
      "end_line" => end_line,
      "total_lines" => total_lines,
      "content" => formatted
    }
  end

  # Willow normalizeMemoryReadPath: clean, require a real path under /memory.
  defp normalize_read_path(raw) do
    cleaned = clean_path(raw)

    cond do
      cleaned in ["", ".", "/"] ->
        raise "memory path is required"

      not String.starts_with?(cleaned, "/memory/") ->
        raise "memory path #{inspect(cleaned)} must stay under /memory"

      true ->
        cleaned
    end
  end

  # Willow formatMemoryReadContent: 0-based slice [start, end) over the
  # newline-split lines, "%6d→line\n" formatting, 1-indexed bounds returned.
  defp format_read_content(content, start_line, num_lines) do
    lines = String.split(content, "\n")
    total = length(lines)

    start = if start_line > 0, do: start_line - 1, else: 0
    start = min(start, total)

    stop = total
    stop = if num_lines > 0 and start + num_lines < stop, do: start + num_lines, else: stop

    if stop == start do
      {"", start + 1, start, total}
    else
      formatted =
        lines
        |> Enum.slice(start, stop - start)
        |> Enum.with_index(start + 1)
        |> Enum.map_join(fn {line, n} -> format_line(n, line) end)

      {formatted, start + 1, stop, total}
    end
  end

  defp format_line(n, line),
    do: String.pad_leading(Integer.to_string(n), 6) <> "→" <> line <> "\n"

  # ---- MemorySearch ----

  # A search reads the manifest once, then the bodies at most
  # @search_read_concurrency at a time, so one search over many files does not
  # take the whole object-storage connection pool. The bound is per search, not
  # per node: concurrent searches each read this many at once. The deadline
  # starts before the manifest read, so it counts that read too; the search
  # starts no body read after it, and one read gets at most
  # @search_read_timeout_ms, so a search answers before the 30 s tool timeout
  # even when storage is slow. A file it could not read makes the answer
  # incomplete instead of failing the whole search.
  @search_read_concurrency 8
  @search_deadline_ms 15_000
  @search_read_timeout_ms 5_000

  @doc false
  def memory_search(args, ctx) do
    query = args |> required_arg("query") |> String.trim()
    if query == "", do: raise("'query' is required")

    limit = args |> int_arg("limit") |> normalize_limit()
    terms = query_terms(query)
    deadline = SystemsClock.monotonic_time(:millisecond) + search_deadline_ms()
    observability = SystemsObservability.Context.capture()

    results =
      ctx.agent_id
      |> memory_files()
      |> SystemsClock.async_stream(
        fn file ->
          SystemsObservability.Context.run(observability, fn ->
            search_file(ctx.agent_id, file, terms, deadline)
          end)
        end,
        max_concurrency: @search_read_concurrency,
        ordered: true,
        timeout: @search_read_timeout_ms,
        on_timeout: :kill_task
      )
      |> Enum.map(fn
        {:ok, result} -> result
        {:exit, _reason} -> :unread
      end)

    hits = for {:ok, file_hits} <- results, hit <- file_hits, do: hit
    unread = Enum.count(results, &(&1 == :unread))

    # Lines that match more terms rank first; the stable sort keeps the
    # path-ascending, line-ascending order among equal scores.
    {top, rest} = hits |> Enum.sort_by(fn {score, _match} -> -score end) |> Enum.split(limit)
    matches = Enum.map(top, fn {_score, match} -> match end)

    %{"matches" => matches, "truncated" => rest != [], "complete" => unread == 0}
    |> then(&if unread > 0, do: Map.put(&1, "unread_files", unread), else: &1)
    |> Jason.encode!()
  end

  defp search_deadline_ms,
    do: SystemsRuntime.get_env(:salix_agent, :memory_search_deadline_ms, @search_deadline_ms)

  # The markdown files under /memory with their blob refs, path-ascending, from
  # one manifest read. An entry without a blob ref has no body to read (no read
  # would ever succeed), so it is not a file the search failed to read.
  defp memory_files(agent_id) do
    case AgentWorkspace.manifest(agent_id) do
      {:ok, vfs} ->
        files =
          for {path, %{"ref" => %{"kind" => "blob", "uuid" => uuid} = ref}} <- vfs,
              is_binary(uuid),
              String.starts_with?(path, "/memory/"),
              String.ends_with?(path, ".md"),
              do: {path, ref}

        Enum.sort_by(files, fn {path, _ref} -> path end)

      {:error, reason} ->
        raise "workspace list failed: #{inspect(reason)}"
    end
  end

  defp search_file(agent_id, {path, ref}, terms, deadline) do
    if SystemsClock.monotonic_time(:millisecond) >= deadline do
      :unread
    else
      case MemoryBodies.fetch(agent_id, ref) do
        {:ok, content} ->
          if String.valid?(content), do: {:ok, file_hits(path, content, terms)}, else: {:ok, []}

        {:error, _reason} ->
          :unread
      end
    end
  end

  defp normalize_limit(limit) when limit <= 0, do: 10
  defp normalize_limit(limit) when limit > 50, do: 50
  defp normalize_limit(limit), do: limit

  # A model often sends several keywords at once ("gitlab token 账号"). Each
  # whitespace-separated term is matched on its own; a whole-query substring
  # match would find nothing unless one line held every word in that order.
  defp query_terms(query) do
    query |> String.downcase() |> String.split(~r/\s+/u, trim: true) |> Enum.uniq()
  end

  defp file_hits(path, content, terms) do
    lines = String.split(content, "\n")
    total = length(lines)

    lines
    |> Enum.with_index()
    |> Enum.flat_map(fn {line, idx} ->
      line = String.downcase(line)

      case Enum.count(terms, &String.contains?(line, &1)) do
        0 -> []
        score -> [{score, build_match(path, lines, total, idx)}]
      end
    end)
  end

  defp build_match(path, lines, total, idx) do
    start = if idx > 0, do: idx - 1, else: idx
    stop = min(idx + 2, total)

    snippet =
      lines
      |> Enum.slice(start, stop - start)
      |> Enum.with_index(start + 1)
      |> Enum.map_join(fn {line, n} -> format_line(n, line) end)

    %{
      "path" => path,
      "line_start" => start + 1,
      "line_end" => stop,
      "snippet" => snippet
    }
  end

  # ---- MemoryWrite ----

  @doc false
  def memory_write(args, ctx) do
    path = args |> required_arg("path") |> clean_path()
    content = required_arg(args, "content")

    if path in ["", "."], do: raise("#{@write_tool_name} requires a path")

    unless allowed_write_path?(path) do
      raise "Unsupported memory path. Use /memory/semantic/user.md, /memory/semantic/agent.md, " <>
              "/memory/semantic/people.md, /memory/semantic/glossary.md, " <>
              "/memory/semantic/environments/<alias>.md, " <>
              "/memory/index.md, /memory/scoped/<name>.md, or /memory/episodes/YYYY-MM-DD.md."
    end

    mode =
      case String.trim(arg(args, "mode")) do
        "" -> "write"
        mode -> mode
      end

    event = execute_write(ctx, path, content, mode)
    {Jason.encode!(%{"ok" => true, "path" => path, "mode" => mode}), [event]}
  end

  @doc """
  Raises unless this activation may change memory, when any of `events`
  writes, deletes or copies onto a `/memory` path. `SalixAgent.Tools` calls it
  on every tool's events before they are committed, so no file tool
  (`memory.write`, `fs.*`, `env.copy`, `migration.import`) reaches memory
  around it.
  """
  @spec authorize_events!([map()], map()) :: :ok
  def authorize_events!(events, ctx) when is_list(events) do
    if Enum.any?(events, &memory_event?/1), do: authorize_writer!(ctx), else: :ok
  end

  def authorize_events!(_events, _ctx), do: :ok

  @doc "True when `path` is in this agent's memory."
  @spec memory_path?(term()) :: boolean()
  def memory_path?(path) when is_binary(path),
    do: path == "/memory" or String.starts_with?(path, "/memory/")

  def memory_path?(_path), do: false

  defp memory_event?(%{} = event) do
    case event["type"] || event[:type] do
      type when type in ["vfs_write", "vfs_delete"] -> memory_path?(event["path"] || event[:path])
      "vfs_copy" -> memory_path?(event["to"] || event[:to])
      _other -> false
    end
  end

  defp memory_event?(_event), do: false

  @doc """
  Raises unless this activation may change memory. A Group's administrator
  can let only named people change it (`memory_writers` on the Group record,
  set on the CFT Data policy page). The person is whoever this activation acts
  for: the sender, or the person a schedule or Loop was made by. With nobody
  to name, the write is refused. The Group's leads (`lead_principals`, written
  only by the CFT sync) may always write, as the inbound whitelist admits
  them, whether or not the organization's strict Swarm governance is on: a
  Swarm made locked under governance (`writers: []`) keeps a writer after the
  switch is turned off.
  """
  @spec authorize_writer!(map()) :: :ok
  def authorize_writer!(ctx) do
    case memory_writers(ctx) do
      %{"restricted" => true, "writers" => writers} when is_list(writers) ->
        unless (key = requester_key(ctx)) && key in writers do
          raise "Memory in this workspace can be changed only by the people an administrator named, " <>
                  "and the person this request is for is not one of them. Nothing was written. " <>
                  "Tell them you cannot remember this for them."
        end

        :ok

      _anyone ->
        :ok
    end
  end

  defp memory_writers(ctx) do
    with group_id when is_binary(group_id) and group_id != "" <- Map.get(ctx, :group_id) do
      tenant_id =
        case Map.get(ctx, :tenant_id) do
          tenant when is_binary(tenant) and tenant != "" -> tenant
          _ -> SalixStore.Ids.tenant_id_from_group!(group_id)
        end

      case SalixAgent.GroupContext.get(group_id, tenant_id) do
        {:ok, group} -> with_leads(group["memory_writers"], group)
        {:error, :not_found} -> nil
        {:error, _reason} -> raise "who may change memory could not be read just now; try again"
      end
    else
      _no_group -> nil
    end
  end

  defp with_leads(%{"restricted" => true, "writers" => writers} = settings, group)
       when is_list(writers),
       do: %{settings | "writers" => writers ++ List.wrap(group["lead_principals"])}

  defp with_leads(settings, _group), do: settings

  defp requester_key(ctx),
    do:
      ctx
      |> SalixStore.ActingPerson.origin()
      |> SalixAgent.Principal.from_origin()
      |> person_key()

  defp person_key({:provider_user, _connect, _user} = principal),
    do: SalixAgent.Principal.encode!(principal)

  defp person_key({:schedule, _id, creator}), do: person_key(creator)
  defp person_key({:api_key, _id, creator}), do: person_key(creator)
  defp person_key(_nobody), do: nil

  defp execute_write(ctx, path, content, "write") do
    if daily_path?(path) do
      raise "#{@write_tool_name} write mode is not allowed for daily memory; use append mode on today's file"
    end

    # A full replacement: nothing of the old note survives. Append mode below
    # keeps what was there.
    prepare_write!(ctx, path, content)
  end

  defp execute_write(ctx, path, content, "append") do
    unless path == today_episode_path() do
      raise "#{@write_tool_name} append mode is only allowed for today's daily memory file"
    end

    existing =
      case AgentWorkspace.read(ctx.agent_id, path) do
        {:ok, body} -> body
        {:error, :not_found} -> ""
        {:error, reason} -> raise "read failed: #{inspect(reason)}"
      end

    new_content =
      cond do
        existing == "" -> content
        String.ends_with?(existing, "\n") -> existing <> content
        true -> existing <> "\n" <> content
      end

    prepare_write!(ctx, path, new_content)
  end

  defp execute_write(_ctx, _path, _content, mode),
    do: raise("#{@write_tool_name} mode #{inspect(mode)} is invalid")

  defp prepare_write!(ctx, path, content) do
    case StorageAuthorization.prepare_write(ctx.agent_id, path, content, ctx) do
      {:ok, event} -> event
      {:error, :too_large} -> raise "file exceeds 10MB cap"
      {:error, reason} -> raise "write failed: #{inspect(reason)}"
    end
  end

  @doc """
  True when `path` is one of the memory files `memory.write` may write
  (willow isAllowedMemoryWritePath): the semantic files, an environment note,
  `/memory/index.md`, a scoped note, or a daily episode of any date. The
  today-only rule belongs to append mode, not to the path. `path` must already
  be clean (absolute, no `.`/`..` segments).
  """
  @spec allowed_write_path?(String.t()) :: boolean()
  def allowed_write_path?(path)
      when path in [
             @semantic_agent_path,
             @semantic_user_path,
             @semantic_people_path,
             @semantic_glossary_path,
             "/memory/index.md"
           ],
      do: true

  def allowed_write_path?(path) when is_binary(path),
    do: environment_path?(path) or daily_path?(path) or scoped_path?(path)

  @doc "True when `path` is a note under `/memory/scoped/`, kept apart from Group memory."
  @spec scoped_path?(String.t()) :: boolean()
  def scoped_path?(path) do
    if String.starts_with?(path, @scoped_dir) and String.ends_with?(path, ".md") do
      rel = binary_part(path, byte_size(@scoped_dir), byte_size(path) - byte_size(@scoped_dir))
      rel != "" and not String.contains?(rel, "/")
    else
      false
    end
  end

  # Willow mempaths.IsEnvironmentPath: a single .md file directly under
  # /memory/semantic/environments (path already cleaned).
  defp environment_path?(path) do
    if String.starts_with?(path, @environments_dir) and String.ends_with?(path, ".md") do
      rel =
        binary_part(
          path,
          byte_size(@environments_dir),
          byte_size(path) - byte_size(@environments_dir)
        )

      rel != "" and not String.contains?(rel, "/")
    else
      false
    end
  end

  # Willow isDailyMemoryPath: /memory/episodes/ prefix, .md suffix, basename
  # parses as YYYY-MM-DD (Go time.Parse("2006-01-02") ≙ strict ISO-8601 date).
  defp daily_path?(path) do
    String.starts_with?(path, "/memory/episodes/") and String.ends_with?(path, ".md") and
      match?(
        {:ok, _},
        path |> Path.basename() |> String.replace_suffix(".md", "") |> Date.from_iso8601()
      )
  end

  @doc """
  Today's daily memory file path (`/memory/episodes/YYYY-MM-DD.md`, local
  date — willow `memoryEpisodePath(memorySnapshotNow().Local())`). Public so
  tests build the same path the append gate enforces.
  """
  @spec today_episode_path() :: String.t()
  def today_episode_path do
    {{y, m, d}, _time} = :calendar.local_time()

    date =
      :io_lib.format("~4..0B-~2..0B-~2..0B", [y, m, d])
      |> IO.iodata_to_binary()

    "/memory/episodes/#{date}.md"
  end

  # ---- helpers ----

  # Go path.Clean for the absolute paths these tools accept: trim, collapse
  # ".."/"."/duplicate slashes via Path.expand (absolute inputs only — a
  # relative input stays as-is and fails the /memory prefix checks, exactly
  # like willow's cleaned-but-relative paths).
  defp clean_path(raw) do
    trimmed = String.trim(to_string(raw))

    if String.starts_with?(trimmed, "/") do
      Path.expand(trimmed)
    else
      trimmed
    end
  end

  defp arg(args, key), do: to_string(args[key] || args[String.to_atom(key)] || "")

  # Missing OR blank (whitespace-only) required arguments raise the Salix
  # extra-tool wording (willow trimmed these fields before its own checks).
  defp required_arg(args, key) do
    value = arg(args, key)
    if String.trim(value) == "", do: raise("'#{key}' is required")
    value
  end

  # start_line / num_lines / limit may arrive as JSON integers or strings.
  defp int_arg(args, key) do
    case args[key] || args[String.to_atom(key)] do
      n when is_integer(n) ->
        n

      s when is_binary(s) ->
        case Integer.parse(String.trim(s)) do
          {n, ""} -> n
          _ -> 0
        end

      _ ->
        0
    end
  end
end
