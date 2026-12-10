defmodule CommaWeb.ProactiveResearch do
  @moduledoc """
  Bounded multi-round (up to 3 rounds) read-only research for proactive screening.

  When screening sees a candidate tied to the owner's active work or personal
  matters or interests and needs cross-source or primary-source context to judge
  or synthesize accurately, it may emit `decision: "investigate"` with 1..3
  read-only queries per round across:

    * `memory` — the owner's personal Router memory (`/memory/semantic/*.md`
      and `/memory/episodes/*.md`, excluding `/memory/scoped/`).
    * `pool` — the owner's current connected-source item pool and recent
      station tasks (zero extra external provider calls).
    * `web_search` — Exa web search for public official rules, deadlines, or facts.
    * `web_read` — Exa contents read for a single public HTTP(S) URL.
    * `github_workflow_runs` — recent GitHub Actions runs across ALL statuses
      (not only failures) via the owner's managed GitHub grant (`owner/repo` or
      `owner/repo:workflow.yml`).
    * `github_run_jobs` — bounded job and step summaries for one GitHub Actions
      run (`owner/repo#run_id`).
    * `github_file` — size-capped UTF-8 repository file read (workflow YAML or
      referenced release script) at a commit SHA or ref (`owner/repo@ref:path`
      or `owner/repo:path`).

  Research is strictly read-only, enforces tight per-round and cumulative
  wall-clock and byte budgets, deduplicates repeated queries across rounds, and
  runs identically against recorded fixtures in `CommaWeb.ProactiveReplay`.
  """

  require Logger

  alias Comma.MemberSourceItems

  alias CommaWeb.{
    ProactiveAttentionSource,
    ProactiveEvidence,
    ProactiveOwner,
    ProactiveTrust,
    RecommendationOAuthSource
  }

  alias SalixAgent.AgentWorkspace
  alias SalixAgent.Tools.Web
  alias SalixStore.{Blob, ProactiveKernel}

  @sources ~w(memory pool web_search web_read github_workflow_runs github_run_jobs github_file)
  @max_rounds 3
  @max_queries 3
  @max_query_chars 200
  @max_matches_per_query 3
  @max_snippet_bytes 650
  @max_github_file_snippet_bytes 3_200
  @max_total_bytes 4_500
  @max_cumulative_bytes 9_000
  @local_context_bytes 2_000
  @timeout_ms 12_000
  @total_timeout_ms 30_000
  @memory_semantic_limit 8
  @memory_episode_limit 14
  @episode_fresh_days 14
  @episode_path_re ~r|^/memory/episodes/(\d{4}-\d{2}-\d{2})\.md$|
  @memory_file_bytes 16_384
  @memory_max_blob_bytes 65_536
  @memory_semantic_budget 32_768
  @memory_total_bytes 65_536
  @pool_item_limit 200
  @station_task_limit 50

  # Minimal grammatical stop-words only (never domain or product nouns).
  @english_stop MapSet.new(~w(
    a an and are as at be been by for from has have how in into is it its of on or
    that the their them there these they this those to was were what when where which
    while who will with would should could your you all any can may might must not but
    our out one also just only more some other over after before about still already
    http https www com org net io mailto
  ))
  @freemail_domains MapSet.new(~w(gmail.com outlook.com hotmail.com yahoo.com icloud.com))
  @cjk_particle_re ~r/[的了着过和与及或在于是有被把将给从到为对向由以按请让使很太更最都也就才还又再只已正要会能可应须不没无非我你他她它们这那哪什么谁怎吗呢吧啊呀哦]/u
  @ticket_re ~r/\b([A-Z]{2,10}-\d{1,7})\b/
  @email_re ~r/[\w.+-]+@[\w-]+(?:\.[\w-]+)+/
  @camel_case_re ~r/\b(?:[A-Z][a-z]+[A-Z][A-Za-z0-9]*|[a-z]+[A-Z][A-Za-z0-9]*)\b/

  @doc "The read-only research sources the screening may query."
  def allowed_sources, do: @sources

  @doc "Maximum investigation rounds allowed per screened matter."
  def max_rounds, do: @max_rounds

  @doc "Maximum cumulative wall-clock milliseconds allowed across all investigation rounds for one matter."
  def total_timeout_ms, do: @total_timeout_ms

  @doc "Merges multi-round research findings while enforcing the cumulative byte budget."
  def merge_findings(prior, fresh, max_bytes \\ @max_cumulative_bytes)
      when is_list(prior) and is_list(fresh) do
    bound_findings(prior ++ fresh, max_bytes)
  end

  @doc false
  def episode_path?(path),
    do: is_binary(path) and String.starts_with?(path, "/memory/episodes/")

  @doc false
  def fresh_episode_path?(path, %Date{} = today, max_days \\ @episode_fresh_days)
      when is_binary(path) do
    case Regex.run(@episode_path_re, path) do
      [_, date_str] ->
        case Date.from_iso8601(date_str) do
          {:ok, ep_date} ->
            diff = Date.diff(today, ep_date)
            diff >= -1 and diff <= max_days

          _ ->
            false
        end

      _ ->
        false
    end
  end

  @doc """
  Validates and bounds model-supplied research queries (at most #{@max_queries}).
  Every `web_read` query must pass the shared `ProactiveEvidence.sanitize_public_fetch_url/1`
  policy boundary and is rejected altogether when `allow_web_read: false` (e.g.
  private Gmail/Outlook or junk mail).
  """
  def normalize_queries(queries, opts \\ [])

  def normalize_queries(queries, opts) when is_list(queries) do
    allowed_sources =
      opts
      |> Keyword.get(:allowed_sources, @sources)
      |> Enum.filter(&(&1 in @sources))

    allow_web_read? = Keyword.get(opts, :allow_web_read, true) == true

    queries
    |> Enum.flat_map(fn
      %{"source" => source, "query" => query} when is_binary(source) and is_binary(query) ->
        query =
          query
          |> String.replace(~r/\s+/u, " ")
          |> String.trim()
          |> String.slice(0, @max_query_chars)

        cond do
          source not in allowed_sources or query == "" ->
            []

          source == "web_read" and not allow_web_read? ->
            []

          source == "web_read" ->
            case ProactiveEvidence.sanitize_public_fetch_url(query) do
              {:ok, clean_url} -> [%{"source" => "web_read", "query" => clean_url}]
              :error -> []
            end

          source == "github_workflow_runs" ->
            case parse_github_workflow_runs_query(query) do
              {:ok, canonical, _parsed} ->
                [%{"source" => "github_workflow_runs", "query" => canonical}]

              :error ->
                []
            end

          source == "github_run_jobs" ->
            case parse_github_run_jobs_query(query) do
              {:ok, canonical, _parsed} ->
                [%{"source" => "github_run_jobs", "query" => canonical}]

              :error ->
                []
            end

          source == "github_file" ->
            case parse_github_file_query(query) do
              {:ok, canonical, _parsed} ->
                [%{"source" => "github_file", "query" => canonical}]

              :error ->
                []
            end

          true ->
            [%{"source" => source, "query" => query}]
        end

      _ ->
        []
    end)
    |> Enum.uniq_by(&{&1["source"], String.downcase(&1["query"])})
    |> Enum.take(@max_queries)
  end

  def normalize_queries(_other, _opts), do: []

  @doc """
  Zero-cost automatic read-only local cross-source lookup (`memory` + `pool`)
  run before screening (zero external network or provider calls).

  Matches only on high-precision structural signals from `matter` (shared
  canonical `ProactiveKernel.strong_keys/1`, ticket codes, meeting attendee
  emails, or title/excerpt overlap anchored by a code/version/domain identifier,
  CamelCase proper noun, or server-verified portrait term) so generic email
  boilerplate never cross-links unrelated notices.
  """
  def local_context(matter, env) when is_map(matter) and is_map(env) do
    spec = local_match_spec(matter)

    if spec.empty? do
      []
    else
      mem_matches =
        case Map.get(env, :local_memory) do
          fun when is_function(fun, 1) -> fun.(spec)
          _ -> []
        end

      pool_matches =
        case Map.get(env, :local_pool) do
          fun when is_function(fun, 1) -> fun.(spec)
          _ -> []
        end

      (Enum.map(Enum.take(mem_matches, 2), &Map.put(&1, "source", "memory")) ++
         Enum.map(Enum.take(pool_matches, 2), &Map.put(&1, "source", "pool")))
      |> bound_items(@local_context_bytes)
    end
  rescue
    _ -> []
  end

  def local_context(_matter, _env), do: []

  @doc """
  Builds a bounded read-only snapshot of personal memory, current pool items,
  and owner-filtered station tasks ONCE per check so screening up to 24 matters
  never repeats `AgentWorkspace` or `StationTaskIndex` reads.
  """
  def snapshot(workspace, ctx, profile, now \\ SystemsClock.utc_now()) do
    personal? = ProactiveOwner.single_owner_workspace?(workspace, profile.user_id)
    agent = workspace["router_agent_id"]
    today = DateTime.to_date(now)

    {memory_docs, memory_docs_status} =
      if personal? and is_binary(agent),
        do: read_runtime_memory_docs(agent, today),
        else: {[], :skipped}

    local_memory_docs = Enum.reject(memory_docs, &episode_path?(&1["path"]))
    {pool_docs, pool_docs_status} = read_runtime_pool_docs(profile.id)

    {station_docs, station_docs_status} =
      if personal? and is_binary(ctx.group_id),
        do: read_runtime_station_docs(ctx.group_id, profile.user_id, workspace),
        else: {[], :skipped}

    %{
      personal?: personal?,
      memory_docs: memory_docs,
      memory_docs_status: memory_docs_status,
      local_memory_docs: local_memory_docs,
      pool_docs: pool_docs,
      pool_docs_status: pool_docs_status,
      station_docs: station_docs,
      station_docs_status: station_docs_status,
      memory_index: build_doc_index(memory_docs),
      local_memory_index: build_doc_index(local_memory_docs),
      pool_index: build_doc_index(pool_docs ++ station_docs)
    }
  end

  @doc "Builds the production read-only lookup environment for one matter."
  def from_runtime(workspace, ctx, profile, exclude_url \\ nil, snap \\ nil) do
    snap = snap || snapshot(workspace, ctx, profile)
    all_pool = snap.pool_docs ++ snap.station_docs
    pool_docs = Enum.reject(all_pool, &(&1["url"] == exclude_url))

    github_source =
      Enum.find(
        profile.sources || [],
        &(&1["kind"] == "managed_oauth" and &1["appId"] == "github" and &1["enabled"] != false)
      )

    build_env(
      snap.memory_docs,
      pool_docs,
      fn query ->
        case Web.search(query, receive_timeout: 8_000, retry: false) do
          {:ok, items} ->
            items
            |> Enum.take(@max_matches_per_query)
            |> Enum.map(&web_match/1)

          _ ->
            []
        end
      end,
      fn url ->
        with {:ok, clean_url} <- ProactiveEvidence.sanitize_public_fetch_url(url),
             {:ok, [item | _]} <-
               Web.contents([clean_url],
                 max_characters: 1_200,
                 receive_timeout: 8_000,
                 retry: false
               ) do
          [web_match(item, 900)]
        else
          _ -> []
        end
      end,
      memory_index: Map.get(snap, :memory_index),
      local_memory_docs: Map.get(snap, :local_memory_docs),
      local_memory_index: Map.get(snap, :local_memory_index),
      pool_index: Map.get(snap, :pool_index),
      github_workflow_runs: fn query ->
        runtime_github_workflow_runs(workspace, profile.user_id, github_source, query)
      end,
      github_run_jobs: fn query ->
        runtime_github_run_jobs(workspace, profile.user_id, github_source, query)
      end,
      github_file: fn query ->
        runtime_github_file(workspace, profile.user_id, github_source, query)
      end
    )
  end

  @doc "Builds a deterministic replay lookup environment from a replay case map."
  def from_replay(kase, exclude_url \\ nil, opts \\ []) do
    today = replay_today(kase, opts)

    memory_docs =
      for %{"path" => path, "text" => text} <- kase["memory"] || [],
          is_binary(path) and is_binary(text) and not String.starts_with?(path, "/memory/scoped/"),
          not episode_path?(path) or is_nil(today) or fresh_episode_path?(path, today),
          do: %{"path" => path, "text" => text}

    pool_docs =
      (kase["pool_items"] || [])
      |> Enum.filter(&(is_map(&1) and &1["url"] != exclude_url))
      |> Enum.map(fn item ->
        %{
          "app" => item["app"] || item["toolkit"] || "pool",
          "title" => item["title"] || "",
          "url" => item["url"],
          "outcome" => item["outcome"] || get_in(item, ["attention", "outcome"]),
          "at" =>
            item["at"] || get_in(item, ["facts", "messageTimestamp"]) || item["changed_at"] ||
              item["first_seen_at"],
          "text" =>
            [item["title"], item["excerpt"], get_in(item, ["context", "text"])]
            |> Enum.filter(&is_binary/1)
            |> Enum.join("\n")
        }
      end)
      |> Kernel.++(
        for %{"title" => title} = task <- kase["tasks"] || [], is_binary(title) do
          %{
            "app" => task["source"] || "task",
            "title" => title,
            "url" => task["url"],
            "outcome" => task["status"] || task["outcome"],
            "at" => task["at"],
            "text" => Enum.join(Enum.filter([title, task["note"]], &is_binary/1), "\n")
          }
        end
      )

    web_pages = List.wrap(kase["web"])
    web_searches = List.wrap(kase["web_search"])
    github_runs = List.wrap(kase["github_runs"])
    github_jobs = List.wrap(kase["github_jobs"])
    github_files = List.wrap(kase["github_files"])

    build_env(
      memory_docs,
      pool_docs,
      &replay_web_search(web_searches, web_pages, &1),
      fn url ->
        case Enum.find(web_pages, &(&1["url"] == url)) do
          %{} = page -> [web_match(page, 900)]
          nil -> []
        end
      end,
      github_workflow_runs: &replay_github_workflow_runs(github_runs, &1),
      github_run_jobs: &replay_github_run_jobs(github_jobs, &1),
      github_file: &replay_github_file(github_files, &1)
    )
  end

  defp replay_today(kase, opts) do
    case Keyword.get(opts, :now) do
      %DateTime{} = dt ->
        DateTime.to_date(dt)

      %Date{} = d ->
        d

      _ ->
        with iso when is_binary(iso) <- kase["now"],
             {:ok, dt, _offset} <- DateTime.from_iso8601(iso) do
          DateTime.to_date(dt)
        else
          _ -> nil
        end
    end
  end

  defp build_env(memory_docs, pool_docs, web_search_fun, web_read_fun, opts) do
    memory_index = Keyword.get(opts, :memory_index) || build_doc_index(memory_docs)

    local_memory_docs =
      Keyword.get(opts, :local_memory_docs) ||
        Enum.reject(memory_docs, &episode_path?(&1["path"]))

    local_memory_index =
      Keyword.get(opts, :local_memory_index) || build_doc_index(local_memory_docs)

    pool_index = Keyword.get(opts, :pool_index) || build_doc_index(pool_docs)

    %{
      memory: fn query ->
        focus = tokens(query)

        memory_docs
        |> search_documents(query, @max_matches_per_query, doc_index: memory_index)
        |> Enum.map(&memory_match(&1, focus))
      end,
      local_memory: fn spec ->
        focus = local_focus_terms(spec)

        local_memory_docs
        |> match_local_documents(spec, 2, local_memory_index)
        |> Enum.map(&memory_match(&1, focus))
      end,
      pool: fn query ->
        focus = tokens(query)

        pool_docs
        |> search_documents(query, @max_matches_per_query, doc_index: pool_index)
        |> Enum.map(&pool_match(&1, focus))
      end,
      local_pool: fn spec ->
        focus = local_focus_terms(spec)

        pool_docs
        |> match_local_documents(spec, 2, pool_index)
        |> Enum.map(&pool_match(&1, focus))
      end,
      web_search: web_search_fun,
      web_read: web_read_fun,
      github_workflow_runs: Keyword.get(opts, :github_workflow_runs, fn _ -> [] end),
      github_run_jobs: Keyword.get(opts, :github_run_jobs, fn _ -> [] end),
      github_file: Keyword.get(opts, :github_file, fn _ -> [] end)
    }
  end

  @doc "Runs bounded parallel read-only queries and returns total-byte-capped findings."
  def run(queries, env, opts \\ []) when is_list(queries) and is_map(env) do
    normalized = normalize_queries(queries, opts)
    timeout_ms = Keyword.get(opts, :timeout_ms, @timeout_ms)

    if normalized == [] do
      []
    else
      normalized
      |> SystemsClock.async_stream(
        fn %{"source" => source, "query" => query} ->
          matches = execute_one(env, source, query)
          %{"source" => source, "query" => query, "matches" => matches}
        end,
        max_concurrency: @max_queries,
        timeout: SystemsClock.timeout(timeout_ms),
        on_timeout: :kill_task,
        ordered: true
      )
      |> Enum.zip(normalized)
      |> Enum.map(fn
        {{:ok, result}, _query} ->
          result

        {{:exit, _reason}, %{"source" => source, "query" => query}} ->
          %{"source" => source, "query" => query, "matches" => []}
      end)
      |> bound_findings(@max_total_bytes)
    end
  end

  defp execute_one(env, source, query) do
    key = String.to_existing_atom(source)

    case Map.get(env, key) do
      fun when is_function(fun, 1) ->
        case fun.(query) do
          list when is_list(list) -> Enum.take(list, @max_matches_per_query)
          _ -> []
        end

      _ ->
        []
    end
  rescue
    _ -> []
  end

  defp read_runtime_memory_docs(agent, today) do
    case AgentWorkspace.read_state(agent) do
      {:ok, %{vfs: vfs}} when is_map(vfs) ->
        paths = Map.keys(vfs)

        semantic_paths =
          paths
          |> Enum.filter(
            &(String.starts_with?(&1, "/memory/semantic/") and String.ends_with?(&1, ".md"))
          )
          |> Enum.reject(&String.starts_with?(&1, "/memory/scoped/"))
          |> Enum.sort()
          |> Enum.take(@memory_semantic_limit)

        episode_paths =
          paths
          |> Enum.filter(&fresh_episode_path?(&1, today))
          |> Enum.sort(:desc)
          |> Enum.take(@memory_episode_limit)

        {semantic_docs, sem_used} =
          read_memory_budget(agent, vfs, semantic_paths, @memory_semantic_budget)

        rem_budget = max(@memory_total_bytes - sem_used, 0)
        {episode_docs, _ep_used} = read_memory_budget(agent, vfs, episode_paths, rem_budget)
        docs = semantic_docs ++ episode_docs
        {docs, {:ok, length(docs)}}

      {:ok, _other} ->
        {[], {:ok, 0}}

      {:error, reason} ->
        Logger.warning(
          "proactive_research_memory_docs_failed agent=#{inspect(agent)} reason=#{inspect(reason)}"
        )

        {[], {:error, reason}}
    end
  rescue
    e ->
      Logger.warning(
        "proactive_research_memory_docs_failed agent=#{inspect(agent)} reason=#{inspect(e)}"
      )

      {[], {:error, e}}
  end

  defp read_memory_budget(agent, vfs, paths, budget) do
    {docs_rev, used} =
      Enum.reduce_while(paths, {[], 0}, fn path, {acc, used} ->
        remaining = budget - used
        entry = Map.get(vfs, path)
        ref = if is_map(entry), do: entry["ref"] || entry[:ref], else: nil
        size = manifest_entry_size(entry, ref)

        cond do
          remaining <= 0 ->
            {:halt, {acc, used}}

          not is_map(ref) or not is_integer(size) or size < 0 or size > @memory_max_blob_bytes ->
            {:cont, {acc, used}}

          true ->
            case Blob.get(agent, ref) do
              {:ok, body} when is_binary(body) and body != "" ->
                if String.valid?(body) do
                  capped = slice_utf8(body, min(@memory_file_bytes, remaining))

                  paras =
                    capped
                    |> split_paragraphs()
                    |> Enum.map(&%{"path" => path, "text" => &1})

                  {:cont, {Enum.reverse(paras, acc), used + byte_size(capped)}}
                else
                  {:cont, {acc, used}}
                end

              _ ->
                {:cont, {acc, used}}
            end
        end
      end)

    {Enum.reverse(docs_rev), used}
  end

  defp manifest_entry_size(entry, ref) do
    cond do
      is_map(entry) and is_integer(entry["size"]) -> entry["size"]
      is_map(entry) and is_integer(entry[:size]) -> entry[:size]
      is_map(ref) and is_integer(ref["size"]) -> ref["size"]
      is_map(ref) and is_integer(ref[:size]) -> ref[:size]
      true -> nil
    end
  end

  defp read_runtime_pool_docs(profile_id) do
    docs =
      profile_id
      |> MemberSourceItems.current_recent(@pool_item_limit)
      |> Enum.reject(&ProactiveTrust.untrusted?/1)
      |> Enum.map(fn item ->
        text =
          [item.title, item.excerpt, get_in(item.context || %{}, ["text"])]
          |> Enum.filter(&is_binary/1)
          |> Enum.join("\n")

        %{
          "app" => item.app || item.toolkit || "pool",
          "title" => item.title || "",
          "url" => item.url,
          "outcome" => get_in(item.attention || %{}, ["outcome"]),
          "at" => pool_item_timestamp(item),
          "text" => text
        }
      end)

    {docs, {:ok, length(docs)}}
  rescue
    e ->
      Logger.warning(
        "proactive_research_pool_docs_failed profile_id=#{inspect(profile_id)} reason=#{inspect(e)}"
      )

      {[], {:error, e}}
  end

  defp pool_item_timestamp(item) do
    case get_in(item.facts || %{}, ["messageTimestamp"]) do
      iso when is_binary(iso) and iso != "" ->
        iso

      _ ->
        case item.changed_at || item.first_seen_at do
          %DateTime{} = dt -> DateTime.to_iso8601(dt)
          _ -> nil
        end
    end
  end

  defp read_runtime_station_docs(group_id, user_id, workspace) do
    case ProactiveOwner.owner_station_rows_result(
           group_id,
           user_id,
           @station_task_limit,
           workspace
         ) do
      {:ok, rows} ->
        docs =
          Enum.map(rows, fn row ->
            %{
              "app" => "station_task",
              "title" => row.title || "",
              "url" => row.url,
              "outcome" => row.status,
              "at" => unix_ms_to_iso(row.last_activity_at || row.created_at),
              "text" => Enum.join(Enum.filter([row.title, row.note], &is_binary/1), "\n")
            }
          end)

        {docs, {:ok, length(docs)}}

      {:error, reason} ->
        Logger.warning(
          "proactive_research_station_docs_failed group_id=#{group_id} user_id=#{user_id} reason=#{inspect(reason)}"
        )

        {[], {:error, reason}}
    end
  end

  defp unix_ms_to_iso(ms) when is_integer(ms),
    do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp unix_ms_to_iso(_other), do: nil

  defp replay_web_search(web_searches, web_pages, query) do
    query_down = String.downcase(query)
    query_tokens = tokens(query)

    matched =
      web_searches
      |> Enum.flat_map(fn entry ->
        triggers =
          case entry["match"] do
            list when is_list(list) -> list
            s when is_binary(s) -> [s]
            _ -> []
          end

        hit? =
          Enum.any?(triggers, fn trigger ->
            t = String.downcase(to_string(trigger))
            t != "" and (String.contains?(query_down, t) or t in query_tokens)
          end)

        if hit?, do: List.wrap(entry["results"]), else: []
      end)

    results =
      if matched != [] do
        matched
      else
        web_pages
        |> Enum.map(fn page ->
          Map.put(
            page,
            "text",
            Enum.join(Enum.filter([page["title"], page["text"]], &is_binary/1), "\n")
          )
        end)
        |> search_documents(query, @max_matches_per_query)
      end

    results
    |> Enum.uniq_by(& &1["url"])
    |> Enum.take(@max_matches_per_query)
    |> Enum.map(&web_match/1)
  end

  defp memory_match(doc, focus) do
    %{"path" => doc["path"], "excerpt" => excerpt_around(doc["text"], focus, @max_snippet_bytes)}
  end

  defp pool_match(doc, focus) do
    %{
      "app" => doc["app"],
      "title" => slice_utf8(doc["title"] || "", 160),
      "url" => doc["url"],
      "outcome" => doc["outcome"],
      "at" => doc["at"],
      "excerpt" => excerpt_around(doc["text"] || "", focus, @max_snippet_bytes)
    }
    |> Map.reject(fn {_k, v} -> v in [nil, ""] end)
  end

  defp local_focus_terms(spec) do
    (MapSet.to_list(spec.tickets) ++
       MapSet.to_list(spec.attendee_emails) ++
       MapSet.to_list(spec.anchor_tokens) ++
       Enum.map(spec.ascii_matchers, &elem(&1, 0)))
    |> Enum.filter(&(is_binary(&1) and byte_size(&1) >= 2))
    |> Enum.uniq()
  end

  defp excerpt_around(text, _focus, max_bytes)
       when not is_binary(text) or byte_size(text) <= max_bytes do
    slice_utf8(text, max_bytes)
  end

  defp excerpt_around(text, focus, max_bytes) when is_list(focus) and focus != [] do
    down = String.downcase(text)

    match_pos =
      focus
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.sort_by(&(-byte_size(&1)))
      |> Enum.find_value(fn term ->
        case :binary.match(down, String.downcase(term)) do
          {pos, _len} -> pos
          :nomatch -> nil
        end
      end)

    if is_integer(match_pos) and match_pos >= div(max_bytes, 2) do
      lead = div(max_bytes, 4)
      raw_start = max(match_pos - lead, 0)
      start = utf8_char_boundary(text, raw_start)

      if start == 0 or start >= byte_size(text) do
        slice_utf8(text, max_bytes)
      else
        tail = binary_part(text, start, byte_size(text) - start)
        "…" <> slice_utf8(tail, max(max_bytes - byte_size("…"), 1))
      end
    else
      slice_utf8(text, max_bytes)
    end
  end

  defp excerpt_around(text, _focus, max_bytes), do: slice_utf8(text, max_bytes)

  defp utf8_char_boundary(_text, pos) when pos <= 0, do: 0

  defp utf8_char_boundary(text, pos) when pos >= byte_size(text), do: byte_size(text)

  defp utf8_char_boundary(text, pos) do
    # Skip UTF-8 continuation bytes (10xxxxxx) forward to the next codepoint start.
    case :binary.at(text, pos) do
      b when b >= 0x80 and b <= 0xBF -> utf8_char_boundary(text, pos + 1)
      _ -> pos
    end
  end

  defp web_match(item, max_bytes \\ 500) do
    %{
      "title" => slice_utf8(item["title"] || "", 160),
      "url" => item["url"],
      "text" => slice_utf8(item["text"] || "", max_bytes)
    }
    |> Map.reject(fn {_k, v} -> v in [nil, ""] end)
  end

  defp runtime_github_workflow_runs(_workspace, _user_id, nil, _query), do: []

  defp runtime_github_workflow_runs(workspace, user_id, source, query) do
    with {:ok, _canonical, {owner, repo, workflow}} <- parse_github_workflow_runs_query(query),
         {:ok, %{"workflow_runs" => runs}} <-
           RecommendationOAuthSource.github_workflow_runs(
             workspace,
             user_id,
             source,
             owner,
             repo,
             workflow
           ) do
      format_github_workflow_runs(runs)
    else
      _ -> []
    end
  end

  defp runtime_github_run_jobs(_workspace, _user_id, nil, _query), do: []

  defp runtime_github_run_jobs(workspace, user_id, source, query) do
    with {:ok, _canonical, {owner, repo, run_id}} <- parse_github_run_jobs_query(query),
         {:ok, %{"jobs" => jobs}} <-
           RecommendationOAuthSource.github_run_jobs(
             workspace,
             user_id,
             source,
             owner,
             repo,
             run_id
           ) do
      format_github_run_jobs(jobs)
    else
      _ -> []
    end
  end

  defp runtime_github_file(_workspace, _user_id, nil, _query), do: []

  defp runtime_github_file(workspace, user_id, source, query) do
    with {:ok, _canonical, {owner, repo, ref, path}} <- parse_github_file_query(query),
         {:ok, file} <-
           RecommendationOAuthSource.github_file(
             workspace,
             user_id,
             source,
             owner,
             repo,
             path,
             ref
           ) do
      [format_github_file(file, ref)]
    else
      _ -> []
    end
  end

  defp replay_github_workflow_runs(recorded, query) do
    with {:ok, _canonical, {owner, repo, workflow}} <- parse_github_workflow_runs_query(query) do
      repo_down = String.downcase("#{owner}/#{repo}")
      wf_down = if is_binary(workflow), do: String.downcase(workflow), else: nil

      recorded
      |> Enum.find_value([], fn entry ->
        entry_repo = String.downcase(to_string(entry["repo"] || ""))

        entry_wf =
          if is_binary(entry["workflow"]), do: String.downcase(entry["workflow"]), else: nil

        if entry_repo == repo_down and
             (is_nil(wf_down) or entry_wf == wf_down or is_nil(entry_wf)) do
          format_github_workflow_runs(List.wrap(entry["workflow_runs"] || entry["runs"]))
        end
      end)
    else
      _ -> []
    end
  end

  defp replay_github_run_jobs(recorded, query) do
    with {:ok, _canonical, {owner, repo, run_id}} <- parse_github_run_jobs_query(query) do
      repo_down = String.downcase("#{owner}/#{repo}")
      run_str = to_string(run_id)

      recorded
      |> Enum.find_value([], fn entry ->
        entry_repo = String.downcase(to_string(entry["repo"] || ""))
        entry_run = to_string(entry["run_id"] || "")

        if entry_repo == repo_down and entry_run == run_str do
          format_github_run_jobs(List.wrap(entry["jobs"]))
        end
      end)
    else
      _ -> []
    end
  end

  defp replay_github_file(recorded, query) do
    with {:ok, _canonical, {owner, repo, ref, path}} <- parse_github_file_query(query) do
      repo_down = String.downcase("#{owner}/#{repo}")

      recorded
      |> Enum.find_value([], fn entry ->
        entry_repo = String.downcase(to_string(entry["repo"] || ""))
        entry_path = entry["path"]
        entry_ref = entry["ref"]

        if entry_repo == repo_down and entry_path == path and
             (is_nil(ref) or is_nil(entry_ref) or entry_ref == ref) do
          [format_github_file(entry, ref || entry_ref)]
        end
      end)
    else
      _ -> []
    end
  end

  defp format_github_workflow_runs(runs) do
    runs
    |> Enum.filter(&is_map/1)
    |> Enum.take(8)
    |> Enum.map(fn run ->
      %{
        "id" => run["id"],
        "name" => run["name"],
        "path" => run["path"],
        "status" => run["status"],
        "conclusion" => run["conclusion"],
        "event" => run["event"],
        "branch" => run["head_branch"] || run["branch"],
        "sha" => run["head_sha"] || run["sha"],
        "attempt" => run["run_attempt"] || run["attempt"],
        "created_at" => run["created_at"],
        "updated_at" => run["updated_at"],
        "url" => run["html_url"] || run["url"]
      }
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
      |> Map.new()
    end)
    |> case do
      [] -> []
      formatted -> [%{"runs" => formatted}]
    end
  end

  defp format_github_run_jobs(jobs) do
    jobs
    |> Enum.filter(&is_map/1)
    |> Enum.take(6)
    |> Enum.map(fn job ->
      steps =
        job["steps"]
        |> List.wrap()
        |> Enum.filter(&is_map/1)
        |> Enum.filter(
          &(&1["conclusion"] in ~w(failure cancelled timed_out) or &1["status"] != "completed")
        )
        |> then(fn interesting ->
          if interesting == [],
            do: Enum.take(List.wrap(job["steps"]), -5),
            else: Enum.take(interesting, 8)
        end)
        |> Enum.map(fn step ->
          %{
            "name" => slice_utf8(to_string(step["name"] || ""), 120),
            "status" => step["status"],
            "conclusion" => step["conclusion"]
          }
          |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
          |> Map.new()
        end)

      %{
        "name" => slice_utf8(to_string(job["name"] || ""), 120),
        "status" => job["status"],
        "conclusion" => job["conclusion"],
        "url" => job["html_url"] || job["url"],
        "steps" => steps
      }
      |> Enum.reject(fn {_k, v} -> v in [nil, "", []] end)
      |> Map.new()
    end)
  end

  defp format_github_file(file, ref) do
    raw = to_string(file["text"] || "")
    text = slice_utf8(raw, @max_github_file_snippet_bytes)
    truncated = byte_size(raw) > byte_size(text)

    %{
      "path" => file["path"],
      "ref" => ref || file["ref"],
      "url" => file["html_url"] || file["url"],
      "text" => text,
      "truncated" => truncated
    }
    |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
    |> Map.new()
  end

  @doc false
  def parse_github_workflow_runs_query(query) when is_binary(query) do
    trimmed = String.trim(query)

    case Regex.run(
           ~r/^([A-Za-z0-9_.-]{1,100})\/([A-Za-z0-9_.-]{1,100})(?::([A-Za-z0-9_.-]{1,120}))?$/,
           trimmed
         ) do
      [_, owner, repo] when owner not in [".", ".."] and repo not in [".", ".."] ->
        {:ok, "#{owner}/#{repo}", {owner, repo, nil}}

      [_, owner, repo, workflow]
      when owner not in [".", ".."] and repo not in [".", ".."] and workflow not in [".", ".."] ->
        {:ok, "#{owner}/#{repo}:#{workflow}", {owner, repo, workflow}}

      _ ->
        :error
    end
  end

  def parse_github_workflow_runs_query(_), do: :error

  @doc false
  def parse_github_run_jobs_query(query) when is_binary(query) do
    trimmed = String.trim(query)

    cond do
      match =
          Regex.run(
            ~r/^([A-Za-z0-9_.-]{1,100})\/([A-Za-z0-9_.-]{1,100})#(\d{1,20})$/,
            trimmed
          ) ->
        [_, owner, repo, run_id] = match

        if owner not in [".", ".."] and repo not in [".", ".."],
          do: {:ok, "#{owner}/#{repo}##{run_id}", {owner, repo, run_id}},
          else: :error

      match =
          Regex.run(
            ~r/^https:\/\/github\.com\/([A-Za-z0-9_.-]{1,100})\/([A-Za-z0-9_.-]{1,100})\/actions\/runs\/(\d{1,20})/,
            trimmed
          ) ->
        [_, owner, repo, run_id] = match

        if owner not in [".", ".."] and repo not in [".", ".."],
          do: {:ok, "#{owner}/#{repo}##{run_id}", {owner, repo, run_id}},
          else: :error

      true ->
        :error
    end
  end

  def parse_github_run_jobs_query(_), do: :error

  @doc false
  def parse_github_file_query(query) when is_binary(query) do
    trimmed = String.trim(query)

    case Regex.run(
           ~r/^([A-Za-z0-9_.-]{1,100})\/([A-Za-z0-9_.-]{1,100})(?:@([A-Za-z0-9_.\/-]{1,80}))?:([^\s]{1,240})$/,
           trimmed
         ) do
      [_, owner, repo, ref, path] ->
        clean_path = String.trim_leading(path, "/")
        segments = String.split(clean_path, "/")
        ref = if ref == "", do: nil, else: ref

        valid_ref? = is_nil(ref) or not String.contains?(ref, "..")

        valid_path? =
          clean_path != "" and not Enum.any?(segments, &(&1 in ["", ".", ".."])) and
            not Regex.match?(
              ~r/(?:^|\/)\.env(?:\.|$)|\.(?:pem|key|p12|jks|keystore|pfx)$/i,
              clean_path
            )

        if owner not in [".", ".."] and repo not in [".", ".."] and valid_ref? and valid_path? do
          canonical =
            if ref,
              do: "#{owner}/#{repo}@#{ref}:#{clean_path}",
              else: "#{owner}/#{repo}:#{clean_path}"

          {:ok, canonical, {owner, repo, ref, clean_path}}
        else
          :error
        end

      _ ->
        :error
    end
  end

  def parse_github_file_query(_), do: :error

  # ---------------------------------------------------------------------------
  # Structural anchor matching for automatic `local_context/2`
  # ---------------------------------------------------------------------------

  defp local_match_spec(matter) do
    headline =
      [matter["title"], matter["excerpt"]]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" ")
      |> strip_urls()
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    strong_keys = ProactiveKernel.strong_keys(matter)

    tickets =
      @ticket_re
      |> Regex.scan(headline, capture: :all_but_first)
      |> List.flatten()
      |> MapSet.new(&String.downcase/1)

    attendee_emails =
      if matter["meeting_prep"] == true or
           ProactiveAttentionSource.confirmed_calendar_matter?(matter) do
        attendees_text =
          [get_in(matter, ["facts", "attendeesSummary"]), matter["excerpt"]]
          |> Enum.filter(&is_binary/1)
          |> Enum.join(" ")

        @email_re
        |> Regex.scan(attendees_text)
        |> List.flatten()
        |> Enum.map(&String.downcase/1)
        |> Enum.reject(&String.starts_with?(&1, ["noreply@", "no-reply@"]))
        |> MapSet.new()
      else
        MapSet.new()
      end

    headline_ascii = ascii_tokens(headline)

    identifiers =
      headline_ascii
      |> Enum.filter(&identifier_token?/1)
      |> MapSet.new()

    camel_tokens =
      @camel_case_re
      |> Regex.scan(headline)
      |> List.flatten()
      |> MapSet.new(&String.downcase/1)

    portrait_terms =
      matter["matchedPortraitTerms"]
      |> List.wrap()
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
      |> Enum.reject(&(&1 == ""))
      |> MapSet.new()

    anchor_tokens =
      identifiers
      |> MapSet.union(camel_tokens)
      |> MapSet.union(portrait_terms)

    empty? =
      MapSet.size(strong_keys) == 0 and
        MapSet.size(tickets) == 0 and
        MapSet.size(attendee_emails) == 0 and
        MapSet.size(anchor_tokens) == 0

    %{
      empty?: empty?,
      strong_keys: strong_keys,
      tickets: tickets,
      attendee_emails: attendee_emails,
      portrait_terms: portrait_terms,
      anchor_tokens: anchor_tokens,
      ascii_matchers: Enum.map(headline_ascii, &{&1, compile_ascii_token_regex(&1)}),
      cjk_runs: cjk_runs(headline)
    }
  end

  defp match_local_documents([], _spec, _limit, _doc_index), do: []

  defp match_local_documents(docs, spec, limit, doc_index) do
    frequent = doc_index.frequent

    docs
    |> Enum.flat_map(fn doc ->
      case score_local_doc(doc, spec, doc_index, frequent) do
        score when score > 0 -> [{score, doc}]
        _ -> []
      end
    end)
    |> Enum.sort_by(&(-elem(&1, 0)))
    |> Enum.take(limit)
    |> Enum.map(&elem(&1, 1))
  end

  defp score_local_doc(doc, spec, doc_index, frequent) do
    doc_text = (doc["title"] || "") <> "\n" <> (doc["text"] || "")
    haystack = String.downcase(doc_text)

    exact_anchor_score =
      strong_key_overlap(doc, spec.strong_keys) * 12 +
        set_hits(spec.tickets, haystack) * 10 +
        set_hits(spec.attendee_emails, haystack) * 8

    if exact_anchor_score > 0 do
      exact_anchor_score
    else
      # Never let the global corpus-frequency cutoff ban the member's own portrait
      # anchor tokens (their primary project/product names naturally appear in >=15%
      # of their personal notes and pool items).
      effective_frequent = MapSet.difference(frequent, spec.anchor_tokens)

      filtered_ascii =
        Enum.reject(spec.ascii_matchers, fn {tok, _re} ->
          MapSet.member?(effective_frequent, tok)
        end)

      filtered_cjk =
        spec.cjk_runs
        |> Enum.map(fn run ->
          Enum.reject(run, fn {_idx, bg} -> MapSet.member?(effective_frequent, bg) end)
        end)
        |> Enum.reject(&(&1 == []))

      {ascii_hits, ascii_score, matched_tokens} =
        Enum.reduce(filtered_ascii, {0, 0.0, MapSet.new()}, fn {tok, regex}, {h, s, matched} ->
          if ascii_token_present?(haystack, tok, regex) do
            {h + 1, s + token_idf(tok, doc_index) * token_weight(tok), MapSet.put(matched, tok)}
          else
            {h, s, matched}
          end
        end)

      {cjk_hits, cjk_score, matched_cjk} =
        score_cjk_runs(haystack, filtered_cjk, doc_index)

      portrait_phrase_hits =
        Enum.count(spec.anchor_tokens, fn tok ->
          not MapSet.member?(matched_tokens, tok) and
            String.length(tok) >= 2 and String.contains?(haystack, tok)
        end)

      anchor_hit? =
        portrait_phrase_hits > 0 or
          Enum.any?(spec.anchor_tokens, fn tok ->
            MapSet.member?(matched_tokens, tok) or MapSet.member?(matched_cjk, tok)
          end)

      code_anchor_hit? =
        Enum.any?(matched_tokens, fn tok ->
          not MapSet.member?(effective_frequent, tok) and
            (String.contains?(tok, ["_", "/"]) and String.length(tok) >= 5)
        end)

      portrait_term_hit? =
        Enum.any?(spec.portrait_terms, fn tok ->
          MapSet.member?(matched_tokens, tok) or MapSet.member?(matched_cjk, tok) or
            (String.length(tok) >= 2 and String.contains?(haystack, tok))
        end)

      total_hits = ascii_hits + cjk_hits + portrait_phrase_hits

      cond do
        code_anchor_hit? -> ascii_score + cjk_score + 6.0
        portrait_term_hit? -> max(ascii_score + cjk_score, 0.5) + portrait_phrase_hits * 3.0 + 2.0
        anchor_hit? and total_hits >= 2 -> ascii_score + cjk_score + portrait_phrase_hits * 3.0
        true -> 0.0
      end
    end
  end

  defp strong_key_overlap(doc, strong_keys) do
    if MapSet.size(strong_keys) == 0 do
      0
    else
      doc_keys =
        ProactiveKernel.strong_keys(%{
          "url" => doc["url"],
          "title" => doc["title"],
          "excerpt" => doc["text"]
        })

      MapSet.intersection(strong_keys, doc_keys) |> MapSet.size()
    end
  end

  defp set_hits(set, haystack) do
    if MapSet.size(set) == 0 do
      0
    else
      Enum.count(set, &String.contains?(haystack, &1))
    end
  end

  defp identifier_token?(token) do
    cond do
      MapSet.member?(@freemail_domains, token) ->
        false

      String.contains?(token, ["_", "/"]) and String.length(token) >= 4 ->
        true

      Regex.match?(~r/^\d+(?:\.\d+)+$/, token) ->
        true

      String.contains?(token, ".") and String.length(token) >= 5 ->
        true

      String.contains?(token, "-") and String.length(token) >= 5 ->
        true

      Regex.match?(~r/^(?=.*[a-z])(?=.*\d)[a-z0-9]{4,}$/, token) and
          not Regex.match?(
            ~r/^\d+(?:am|pm|st|nd|rd|th|px|ms|mb|gb|kb|hz|fps|min|hr|hrs|sec|day|days)$/,
            token
          ) ->
        true

      true ->
        false
    end
  end

  # ---------------------------------------------------------------------------
  # IDF-weighted document search for explicit `investigate` queries
  # ---------------------------------------------------------------------------

  @doc false
  def search_documents(docs, query, limit, opts \\ []) when is_list(docs) and is_binary(query) do
    doc_index = Keyword.get(opts, :doc_index) || build_doc_index(docs)
    q_ascii = ascii_tokens(query)
    q_cjk_runs = cjk_runs(query)
    q_down = String.downcase(String.trim(query))

    if (q_ascii == [] and q_cjk_runs == [] and q_down == "") or docs == [] do
      []
    else
      q_ascii_matchers = Enum.map(q_ascii, &{&1, compile_ascii_token_regex(&1)})

      docs
      |> Enum.map(fn doc ->
        haystack = String.downcase((doc["title"] || "") <> "\n" <> (doc["text"] || ""))
        score = score_query(haystack, q_down, q_ascii_matchers, q_cjk_runs, doc_index)
        {score, doc}
      end)
      |> Enum.filter(fn {score, _doc} -> score > 0.0 end)
      |> Enum.sort_by(&(-elem(&1, 0)))
      |> Enum.take(limit)
      |> Enum.map(&elem(&1, 1))
    end
  end

  defp score_query(haystack, q_down, q_ascii_matchers, q_cjk_runs, doc_index) do
    exact_bonus =
      if q_down != "" and String.length(q_down) <= 80 and String.contains?(haystack, q_down),
        do: 6.0,
        else: 0.0

    ascii_score =
      Enum.reduce(q_ascii_matchers, 0.0, fn {token, regex}, acc ->
        if ascii_token_present?(haystack, token, regex),
          do: acc + token_idf(token, doc_index) * token_weight(token),
          else: acc
      end)

    {_cjk_hits, cjk_score, _matched} = score_cjk_runs(haystack, q_cjk_runs, doc_index)
    exact_bonus + ascii_score + cjk_score
  end

  defp score_cjk_runs(haystack, cjk_runs, doc_index) do
    Enum.reduce(cjk_runs, {0, 0.0, MapSet.new()}, fn indexed_bigrams, {h0, s0, seen0} ->
      {hits, score, seen, _last_idx} =
        Enum.reduce(indexed_bigrams, {h0, s0, seen0, -2}, fn {idx, bg},
                                                             {h, s, seen_set, last_idx} ->
          if idx != last_idx + 1 and not MapSet.member?(seen_set, bg) and
               String.contains?(haystack, bg) do
            {h + 1, s + token_idf(bg, doc_index) * 2.5, MapSet.put(seen_set, bg), idx}
          else
            {h, s, seen_set, last_idx}
          end
        end)

      {hits, score, seen}
    end)
  end

  defp build_doc_index(docs) when is_list(docs) do
    n = length(docs)

    df =
      Enum.reduce(docs, %{}, fn doc, counts ->
        text = ((doc["title"] || "") <> "\n" <> (doc["text"] || "")) |> strip_urls()
        doc_tokens = MapSet.new(tokens(text))

        Enum.reduce(doc_tokens, counts, fn token, acc ->
          Map.update(acc, token, 1, &(&1 + 1))
        end)
      end)

    frequent =
      if n >= 4 do
        threshold = max(3, ceil(n * 0.15))

        Enum.reduce(df, MapSet.new(), fn {token, count}, acc ->
          if count >= threshold, do: MapSet.put(acc, token), else: acc
        end)
      else
        MapSet.new()
      end

    %{n: max(n, 1), df: df, frequent: frequent}
  end

  defp build_doc_index(_docs), do: %{n: 1, df: %{}, frequent: MapSet.new()}

  defp token_idf(token, %{n: n, df: df}) do
    doc_freq = Map.get(df, token, 0)
    :math.log((n + 1) / (doc_freq + 1)) + 1.0
  end

  defp token_weight(token) do
    cond do
      String.contains?(token, [".", "/", "-", "_"]) -> 3.0
      String.length(token) >= 4 -> 2.0
      true -> 1.0
    end
  end

  defp compile_ascii_token_regex(token) do
    escaped = Regex.escape(token)

    pattern =
      if String.length(token) >= 4 and not String.contains?(token, [".", "/", "-", "_"]) do
        "(?:^|[^a-z0-9])" <> escaped <> "(?:s|es)?(?:$|[^a-z0-9])"
      else
        "(?:^|[^a-z0-9])" <> escaped <> "(?:$|[^a-z0-9])"
      end

    case Regex.compile(pattern, "u") do
      {:ok, regex} -> regex
      _ -> nil
    end
  end

  defp ascii_token_present?(haystack, _token, %Regex{} = regex),
    do: Regex.match?(regex, haystack)

  defp ascii_token_present?(haystack, token, nil),
    do: String.contains?(haystack, token)

  @doc false
  def tokens(text) when is_binary(text) do
    cjk =
      text
      |> cjk_runs()
      |> Enum.flat_map(fn indexed -> Enum.map(indexed, &elem(&1, 1)) end)

    Enum.uniq(ascii_tokens(text) ++ cjk)
  end

  def tokens(_other), do: []

  defp ascii_tokens(text) when is_binary(text) do
    down = String.downcase(text)

    ~r/[a-z][a-z0-9._\/-]{2,}|[a-z]\d+|\d+(?:\.\d+)+/u
    |> Regex.scan(down)
    |> List.flatten()
    |> Enum.map(&String.replace(&1, ~r/^[._\/-]+|[._\/-]+$/u, ""))
    |> Enum.reject(&(&1 == "" or MapSet.member?(@english_stop, &1)))
    |> Enum.uniq()
  end

  defp cjk_runs(text) when is_binary(text) do
    text
    |> String.downcase()
    |> String.replace(@cjk_particle_re, " ")
    |> then(&Regex.scan(~r/\p{Han}{2,}/u, &1))
    |> List.flatten()
    |> Enum.map(fn run ->
      run
      |> String.graphemes()
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.map(&Enum.join/1)
      |> Enum.with_index()
      |> Enum.map(fn {bg, idx} -> {idx, bg} end)
    end)
    |> Enum.reject(&(&1 == []))
  end

  defp split_paragraphs(body) do
    body
    |> String.split(~r/\R\s*\R/u)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp bound_items(items, max_bytes) do
    items
    |> Enum.reduce_while({[], max_bytes}, fn item, {kept, budget} ->
      size = byte_size(Jason.encode!(item))
      if size > budget, do: {:halt, {kept, budget}}, else: {:cont, {[item | kept], budget - size}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp bound_findings(findings, max_bytes) do
    findings
    |> Enum.reduce_while({[], max_bytes}, fn entry, {kept, budget} ->
      size = byte_size(Jason.encode!(entry))

      cond do
        size <= budget ->
          {:cont, {[entry | kept], budget - size}}

        budget > 200 ->
          trimmed = trim_finding(entry, budget)
          trimmed_size = byte_size(Jason.encode!(trimmed))

          if trimmed_size <= budget,
            do: {:halt, {[trimmed | kept], budget - trimmed_size}},
            else: {:halt, {kept, budget}}

        true ->
          {:halt, {kept, budget}}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp trim_finding(entry, budget) do
    matches =
      entry["matches"]
      |> Enum.reduce_while({[], max(budget - 160, 0)}, fn match, {acc, rem} ->
        size = byte_size(Jason.encode!(match))
        if size <= rem, do: {:cont, {[match | acc], rem - size}}, else: {:halt, {acc, rem}}
      end)
      |> elem(0)
      |> Enum.reverse()

    Map.put(entry, "matches", matches)
  end

  defp strip_urls(text) when is_binary(text) do
    text
    |> String.replace(~r/https?:\/\/[^\s<>\]\)"'）】，。；、|]+/iu, " ")
    |> String.replace(~r/mailto:[^\s<>\]\)"'）】，。；、|]+/iu, " ")
  end

  defp strip_urls(_other), do: ""

  defp slice_utf8(text, max_bytes), do: Comma.ProactiveText.slice_utf8(text, max_bytes)
end
