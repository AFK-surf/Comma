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
    * `github_issue` — bounded metadata, body, and newest conversation comments
      for one GitHub issue or pull request (`owner/repo#number` or URL).
    * `slack_search` — bounded read-only Slack `search.messages` query via the
      owner's managed Slack grant (`keywords` or `in:#channel keywords`),
      returning newest matches with attachment text and immediate neighbors.

  Research is strictly read-only, enforces tight per-round and cumulative
  wall-clock and byte budgets, deduplicates repeated queries across rounds, and
  runs identically against recorded fixtures in `CommaWeb.ProactiveReplay`.
  """

  require Logger

  alias Comma.{MemberSourceItems, Repo}
  alias Comma.Data.RecommendationProfile

  alias CommaWeb.{
    MemberPortrait,
    ProactiveAttentionSource,
    ProactiveEvidence,
    ProactiveOwner,
    ProactiveTrust,
    RecommendationMemberIdentity,
    RecommendationMemberRead,
    RecommendationOAuthSource,
    SlackLocalMirror
  }

  alias SalixAgent.AgentWorkspace
  alias SalixAgent.Tools.Web
  alias SalixStore.{Blob, ProactiveKernel}

  @sources ~w(memory pool web_search web_read github_workflow_runs github_run_jobs github_file github_issue slack_search)
  @max_rounds 3
  @max_queries 3
  @max_query_chars 200
  @max_slack_query_chars 140
  @max_slack_neighbor_bytes 160
  @slack_id_re ~r/^[CDGWU][A-Z0-9]{7,}$/
  @slack_host_re ~r/^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+slack\.com$/
  @slack_permalink_path_re ~r|^/archives/([CDGW][A-Z0-9]+)/p(\d{10,})$|
  @slack_in_channel_re ~r/(?:^|\s)in:#([^\s,.;:!?()\[\]{}"'`]+)/iu
  @url_token_re ~r/https?:\/\/[^\s<>)\]]+/i
  @max_matches_per_query 3
  @max_snippet_bytes 650
  @max_github_file_snippet_bytes 3_200
  @max_github_issue_body_bytes 1_200
  @max_github_issue_comments 5
  @max_github_comment_bytes 300
  @github_comments_per_page 30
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

          source == "github_issue" ->
            case parse_github_issue_query(query) do
              {:ok, canonical, _parsed} ->
                [%{"source" => "github_issue", "query" => canonical}]

              :error ->
                []
            end

          source == "slack_search" ->
            case parse_slack_search_query(query) do
              {:ok, canonical} ->
                [%{"source" => "slack_search", "query" => canonical}]

              :error ->
                []
            end

          true ->
            [%{"source" => source, "query" => query}]
        end

      _ ->
        []
    end)
    |> Enum.uniq_by(&query_key/1)
    |> Enum.take(@max_queries)
  end

  def normalize_queries(_other, _opts), do: []

  @doc false
  def query_key(%{"source" => "github_file", "query" => query}) do
    # GitHub folds repository names, but refs and paths are case sensitive.
    [repo | suffix] = String.split(query, ~r/(?=[@:])/, parts: 2)
    {"github_file", String.downcase(repo) <> Enum.join(suffix)}
  end

  def query_key(%{"source" => source, "query" => query}), do: {source, String.downcase(query)}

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

    slack_grant = pin_slack_grant(workspace, profile)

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
      pool_index: build_doc_index(pool_docs ++ station_docs),
      slack_grant: slack_grant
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

    slack_grant =
      if Map.has_key?(snap, :slack_grant),
        do: snap.slack_grant,
        else: pin_slack_grant(workspace, profile)

    build_env(
      snap.memory_docs,
      pool_docs,
      fn query ->
        case Web.search(query, provider: :exa, receive_timeout: 8_000, retry: false) do
          {:ok, items} ->
            items
            |> Enum.take(@max_matches_per_query)
            |> Enum.map(&web_match/1)

          _ ->
            {:error, :unavailable}
        end
      end,
      fn url, deadline_ms ->
        with {:ok, clean_url} <- ProactiveEvidence.sanitize_public_fetch_url(url),
             {:ok, [item | _]} <-
               Web.contents([clean_url],
                 max_characters: 1_200,
                 deadline_ms: deadline_ms,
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
      end,
      github_issue: fn query ->
        runtime_github_issue(workspace, profile.user_id, github_source, query)
      end,
      slack_search: fn query ->
        runtime_slack_search(workspace, profile, slack_grant, query, exclude_url)
      end,
      slack_search_telemetry: true
    )
    |> snapshot_reader(:memory, snap[:memory_docs_status])
    |> snapshot_reader(:pool, snap[:pool_docs_status])
  end

  defp snapshot_reader(env, _, {:ok, _}), do: env
  defp snapshot_reader(env, _, :ok), do: env
  defp snapshot_reader(env, key, _), do: Map.put(env, key, fn _ -> {:error, :unavailable} end)

  @doc "Builds a deterministic replay lookup environment from a replay case map."
  def from_replay(kase, exclude_url \\ nil, opts \\ []) do
    now_dt = replay_now(kase, opts)
    today = replay_today(now_dt, opts)

    now_unix =
      if match?(%DateTime{}, now_dt),
        do: DateTime.to_unix(now_dt, :microsecond) / 1_000_000,
        else: nil

    exclude_ref = parse_exclude_slack_ref(exclude_url)

    memory_docs =
      for %{"path" => path, "text" => text} <- kase["memory"] || [],
          is_binary(path) and is_binary(text) and not String.starts_with?(path, "/memory/scoped/"),
          not episode_path?(path) or is_nil(today) or fresh_episode_path?(path, today),
          cleaned = MemberPortrait.research_text(path, text),
          String.trim(cleaned) != "",
          do: %{"path" => path, "text" => cleaned}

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
    github_issues = List.wrap(kase["github_issues"])
    slack_searches = List.wrap(kase["slack_search"])

    {slack_corpus_docs, slack_corpus_index} =
      prepare_replay_slack_corpus(kase, exclude_ref, now_unix)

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
      github_file: &replay_github_file(github_files, &1),
      github_issue: &replay_github_issue(github_issues, &1),
      slack_search:
        &replay_slack_search(
          slack_searches,
          slack_corpus_docs,
          slack_corpus_index,
          &1,
          exclude_ref,
          now_unix
        )
    )
  end

  defp replay_now(kase, opts) do
    case Keyword.get(opts, :now) do
      %DateTime{} = dt ->
        dt

      _ ->
        with iso when is_binary(iso) <- kase["now"],
             {:ok, dt, _offset} <- DateTime.from_iso8601(iso) do
          dt
        else
          _ -> nil
        end
    end
  end

  defp replay_today(now_dt, opts) do
    case Keyword.get(opts, :now) do
      %DateTime{} = dt -> DateTime.to_date(dt)
      %Date{} = d -> d
      _ -> if match?(%DateTime{}, now_dt), do: DateTime.to_date(now_dt), else: nil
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
      github_file: Keyword.get(opts, :github_file, fn _ -> [] end),
      github_issue: Keyword.get(opts, :github_issue, fn _ -> [] end),
      slack_search: Keyword.get(opts, :slack_search, fn _ -> [] end),
      slack_search_telemetry: Keyword.get(opts, :slack_search_telemetry, false)
    }
  end

  @doc "Runs bounded parallel read-only queries and returns total-byte-capped findings."
  def run(queries, env, opts \\ []) when is_list(queries) and is_map(env) do
    run_batch(queries, env, opts).findings
  end

  @doc false
  def run_batch(queries, env, opts) do
    normalized = normalize_queries(queries, opts)
    timeout_ms = Keyword.get(opts, :timeout_ms, @timeout_ms)
    telemetry? = Map.get(env, :slack_search_telemetry) == true

    if normalized == [] do
      batch([], [])
    else
      run_started_ms = if telemetry?, do: SystemsClock.monotonic_time(:millisecond)

      deadline_ms =
        case timeout_ms do
          :infinity ->
            opts[:deadline_ms]

          ms ->
            stop = SystemsClock.monotonic_time(:millisecond) + ms
            min(stop, opts[:deadline_ms] || stop)
        end

      normalized
      |> SystemsClock.async_stream(
        fn %{"source" => source, "query" => query} ->
          {matches, telemetry} = execute_one(env, source, query, deadline_ms)

          result = %{
            "source" => source,
            "query" => display_research_query(source, query),
            "matches" => matches
          }

          {mark_read(result, telemetry), telemetry}
        end,
        max_concurrency: @max_queries,
        timeout: SystemsClock.timeout(timeout_ms),
        on_timeout: :kill_task,
        ordered: true
      )
      |> Enum.zip(normalized)
      |> Enum.map(fn
        {{:ok, {result, telemetry}}, %{"source" => "slack_search"}} ->
          if telemetry? and is_map(telemetry), do: log_slack_search_telemetry(telemetry)
          result

        {{:ok, {result, _telemetry}}, _query} ->
          result

        {{:exit, reason}, %{"source" => source, "query" => query}} ->
          if source == "slack_search" and telemetry? do
            outcome = if reason == :timeout, do: "timeout", else: "exception"
            duration_ms = max(SystemsClock.monotonic_time(:millisecond) - run_started_ms, 0)
            log_slack_search_telemetry(%{outcome: outcome, duration_ms: duration_ms})
          end

          failed_query(source, query, reason)
      end)
      |> then(&batch(normalized, &1))
    end
  end

  @doc false
  def failed_queries(queries, reason) do
    Enum.map(queries, &failed_query(&1["source"], &1["query"], reason))
  end

  defp failed_query(source, query, reason) do
    %{
      "source" => source,
      "query" => display_research_query(source, query),
      "matches" => [],
      "status" => if(reason == :timeout, do: "timeout", else: "unavailable")
    }
  end

  @doc false
  def batch(_queries, %{query_outcomes: _, findings: _} = batch), do: batch

  def batch(queries, entries) do
    # Capture every result before either the round or the cumulative budget cuts text.
    outcomes =
      queries
      |> Enum.with_index()
      |> Map.new(fn {%{"source" => source, "query" => target} = q, index} ->
        display = display_research_query(source, target)

        status =
          case Enum.at(entries, index) do
            %{"source" => ^source, "query" => ^display} = result -> outcome(result)
            _ -> :unavailable
          end

        {query_key(q), status}
      end)

    %{query_outcomes: outcomes, findings: bound_findings(entries, @max_total_bytes)}
  end

  for status <- [:denied, :unavailable, :timeout, :no_grant, :partial] do
    defp outcome(%{"status" => unquote(Atom.to_string(status))}), do: unquote(status)
  end

  defp outcome(%{"source" => "github_file", "matches" => [%{"text" => text}]})
       when is_binary(text) and text != "", do: :ok

  defp outcome(%{"source" => "github_file"}), do: :unavailable
  defp outcome(_), do: :ok

  defp mark_read(result, reason) do
    status =
      case reason do
        {:error, {:oauth_provider_http, code}} when code in [401, 403] ->
          :denied

        {:error, reason} when reason in [:timeout, :member_read_deadline] ->
          :timeout

        {:error, :no_grant} ->
          :no_grant

        {:error, _} ->
          :unavailable

        :partial ->
          :partial

        %{outcome: "no_grant"} ->
          :no_grant

        %{outcome: outcome} when outcome != "ok" ->
          :unavailable

        _ ->
          if result["matches"] == [] and
               result["source"] in ~w(github_file github_issue github_run_jobs web_read),
             do: :unavailable,
             else: :ok
      end

    if status == :ok, do: result, else: Map.put(result, "status", Atom.to_string(status))
  end

  defp fit_text(_, budget) when budget <= 0, do: ""

  defp fit_text(text, budget) do
    prefix = slice_utf8(text, budget)
    excess = byte_size(Jason.encode!(prefix)) - 2 - budget
    if excess <= 0, do: prefix, else: fit_text(prefix, div(budget * budget, budget + excess))
  end

  defp execute_one(env, source, query, deadline_ms) do
    key = String.to_existing_atom(source)
    track? = source == "slack_search" and Map.get(env, :slack_search_telemetry) == true
    started_ms = if track?, do: SystemsClock.monotonic_time(:millisecond)

    try do
      case Map.get(env, key) do
        fun when is_function(fun, 1) or (source == "web_read" and is_function(fun, 2)) ->
          result = if is_function(fun, 2), do: fun.(query, deadline_ms), else: fun.(query)

          case result do
            {:slack_search_result, list, %{} = meta} when is_list(list) ->
              kept = Enum.take(list, @max_matches_per_query)

              telemetry =
                if track? do
                  if meta[:outcome] == "ok",
                    do: Map.put(meta, :kept_matches, length(kept)),
                    else: meta
                else
                  meta
                end

              {kept, telemetry}

            {:partial, list} when source == "github_issue" and is_list(list) ->
              {list, :partial}

            {:error, _} = error when not track? ->
              {[], error}

            list when is_list(list) ->
              kept = Enum.take(list, @max_matches_per_query)

              telemetry =
                if track? do
                  %{
                    outcome: "ok",
                    raw_matches: length(list),
                    kept_matches: length(kept),
                    duration_ms: max(SystemsClock.monotonic_time(:millisecond) - started_ms, 0)
                  }
                end

              {kept, telemetry}

            _ ->
              telemetry =
                if track?,
                  do: %{
                    outcome: "search_error",
                    duration_ms: max(SystemsClock.monotonic_time(:millisecond) - started_ms, 0)
                  }

              {[], telemetry || {:error, :unavailable}}
          end

        _ ->
          telemetry =
            if track?,
              do: %{
                outcome: "no_grant",
                duration_ms: max(SystemsClock.monotonic_time(:millisecond) - started_ms, 0)
              }

          {[], telemetry || {:error, :unavailable}}
      end
    rescue
      _ ->
        telemetry =
          if track?,
            do: %{
              outcome: "exception",
              duration_ms: max(SystemsClock.monotonic_time(:millisecond) - started_ms, 0)
            }

        {[], telemetry || {:error, :unavailable}}
    catch
      _, _ ->
        telemetry =
          if track?,
            do: %{
              outcome: "exception",
              duration_ms: max(SystemsClock.monotonic_time(:millisecond) - started_ms, 0)
            }

        {[], telemetry || {:error, :unavailable}}
    end
  end

  defp log_slack_search_telemetry(%{
         outcome: "ok",
         raw_matches: raw,
         kept_matches: kept,
         duration_ms: duration_ms
       }) do
    Logger.info(
      "proactive_research_slack_search outcome=ok raw_matches=#{raw} kept_matches=#{kept} duration_ms=#{duration_ms}"
    )
  end

  defp log_slack_search_telemetry(%{outcome: outcome, duration_ms: duration_ms}) do
    Logger.info("proactive_research_slack_search outcome=#{outcome} duration_ms=#{duration_ms}")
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
                  text = MemberPortrait.research_text(path, body)
                  capped = slice_utf8(text, min(@memory_file_bytes, remaining))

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
          "toolkit" => item.toolkit,
          "source_id" => item.source_id,
          "title" => item.title || "",
          "url" => item.url,
          "outcome" => get_in(item.attention || %{}, ["outcome"]),
          "at" => pool_item_timestamp(item),
          "message_timestamp" => get_in(item.facts || %{}, ["messageTimestamp"]),
          "sender" =>
            get_in(item.facts || %{}, ["from"]) || get_in(item.facts || %{}, ["sender"]),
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

  defp runtime_github_workflow_runs(_workspace, _user_id, nil, _query), do: {:error, :no_grant}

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
      {:error, _} = error -> error
      _ -> {:error, :unavailable}
    end
  end

  defp runtime_github_run_jobs(_workspace, _user_id, nil, _query), do: {:error, :no_grant}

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
      {:error, _} = error -> error
      _ -> {:error, :unavailable}
    end
  end

  defp runtime_github_file(_workspace, _user_id, nil, _query), do: {:error, :no_grant}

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
      {:error, reason} -> {:error, reason}
      _ -> []
    end
  end

  defp runtime_github_issue(_workspace, _user_id, nil, _query), do: {:error, :no_grant}

  defp runtime_github_issue(workspace, user_id, source, query) do
    with {:ok, _canonical, {owner, repo, number}} <- parse_github_issue_query(query) do
      deadline = RecommendationMemberRead.deadline(@timeout_ms - 1_000)
      base = "https://api.github.com/repos/#{owner}/#{repo}"
      issue_url = "#{base}/issues/#{number}"
      comments_url = "#{issue_url}/comments?per_page=#{@github_comments_per_page}"

      {issue_res, comments_res} =
        RecommendationMemberRead.both(
          fn ->
            RecommendationOAuthSource.member_get(
              workspace,
              user_id,
              source,
              issue_url,
              deadline,
              retry: false
            )
          end,
          fn ->
            RecommendationOAuthSource.member_get(
              workspace,
              user_id,
              source,
              comments_url,
              deadline,
              kind: "github_comments",
              retry: false
            )
          end
        )

      case issue_res do
        {:ok, issue} when is_map(issue) ->
          pr? = is_map(issue["pull_request"])
          total_comments = issue["comments"]

          need_last_page? =
            is_integer(total_comments) and total_comments > @github_comments_per_page

          {pull_res, tail_res} =
            if pr? or need_last_page? do
              RecommendationMemberRead.both(
                fn ->
                  if pr? do
                    RecommendationOAuthSource.member_get(
                      workspace,
                      user_id,
                      source,
                      "#{base}/pulls/#{number}",
                      deadline,
                      retry: false
                    )
                  else
                    :skip
                  end
                end,
                fn ->
                  if need_last_page? do
                    last_page = div(total_comments - 1, @github_comments_per_page) + 1

                    RecommendationOAuthSource.member_get(
                      workspace,
                      user_id,
                      source,
                      "#{comments_url}&page=#{last_page}",
                      deadline,
                      kind: "github_comments",
                      retry: false
                    )
                  else
                    :skip
                  end
                end
              )
            else
              {:skip, :skip}
            end

          obj =
            case pull_res do
              {:ok, %{} = pull} -> pull
              _ -> issue
            end

          fetched_page =
            if need_last_page?,
              do: div(total_comments - 1, @github_comments_per_page) + 1,
              else: 1

          final_comments = obj["comments"]

          page_stale? =
            is_integer(final_comments) and
              final_comments > fetched_page * @github_comments_per_page

          {comments, truncated?} =
            cond do
              page_stale? ->
                {[], true}

              need_last_page? ->
                case tail_res do
                  {:ok, %{"comments" => [_ | _] = list}} -> {list, true}
                  _ -> {[], true}
                end

              match?({:ok, %{"comments" => list}} when is_list(list), comments_res) ->
                {:ok, %{"comments" => list}} = comments_res
                {list, false}

              true ->
                {[], true}
            end

          matches = [format_github_issue(obj, comments, truncated?)]

          partial? =
            page_stale? or (pr? and not match?({:ok, %{}}, pull_res)) or
              (match?({:ok, %{"comments" => []}}, comments_res) and
                 Enum.any?([total_comments, final_comments], &(is_integer(&1) and &1 > 0))) or
              not match?({:ok, %{"comments" => list}} when is_list(list), comments_res) or
              (need_last_page? and not match?({:ok, %{"comments" => [_ | _]}}, tail_res))

          if partial?, do: {:partial, matches}, else: matches

        {:error, _} = error ->
          error

        _ ->
          {:error, :unavailable}
      end
    else
      _ -> []
    end
  end

  defp select_enabled_slack_source(sources) when is_list(sources) do
    Enum.find(sources, fn source ->
      is_map(source) and source["enabled"] == true and source["kind"] == "managed_oauth" and
        source["appId"] == "slack" and is_binary(source["connectionId"]) and
        source["connectionId"] != ""
    end)
  end

  defp select_enabled_slack_source(_sources), do: nil

  defp pin_slack_grant(workspace, %RecommendationProfile{} = profile) do
    with %{} = source <- select_enabled_slack_source(profile.sources),
         {:ok, identity} <-
           RecommendationMemberIdentity.resolve(workspace, profile.user_id, source) do
      %{source: source, connection_id: source["connectionId"], identity: identity}
    else
      _ -> nil
    end
  end

  defp pin_slack_grant(_workspace, _profile), do: nil

  defp current_authorized_slack_source(%RecommendationProfile{id: id, user_id: user_id}, conn_id)
       when not is_nil(id) and is_binary(conn_id) and conn_id != "" do
    case Repo.get(RecommendationProfile, id) do
      %RecommendationProfile{user_id: ^user_id, sources: sources} when is_list(sources) ->
        case Enum.find(sources, fn source ->
               is_map(source) and source["enabled"] == true and source["kind"] == "managed_oauth" and
                 source["appId"] == "slack" and source["connectionId"] == conn_id
             end) do
          %{} = source -> {:ok, source}
          nil -> {:error, :slack_source_disabled}
        end

      _ ->
        {:error, :profile_missing}
    end
  end

  defp current_authorized_slack_source(_profile, _conn_id), do: {:error, :slack_source_disabled}

  defp runtime_slack_search(_workspace, _profile, nil, _query, _exclude_url) do
    {:slack_search_result, [], %{outcome: "no_grant", duration_ms: 0}}
  end

  defp runtime_slack_search(
         workspace,
         %RecommendationProfile{} = profile,
         %{connection_id: conn_id, identity: pinned_identity},
         query,
         exclude_url
       ) do
    started_ms = SystemsClock.monotonic_time(:millisecond)

    with {:query, {:ok, canonical}} <- {:query, parse_slack_search_query(query)},
         {:pre_auth, {:ok, live_source}} <-
           {:pre_auth, current_authorized_slack_source(profile, conn_id)},
         {:search, {:ok, matches, workspace_id}} <-
           {:search,
            RecommendationOAuthSource.slack_search(
              workspace,
              profile.user_id,
              live_source,
              canonical,
              RecommendationMemberRead.deadline(),
              expected_subject: pinned_identity
            )},
         {:post_auth, {:ok, post_source}} <-
           {:post_auth, current_authorized_slack_source(profile, conn_id)},
         {:post_id, {:ok, ^pinned_identity}} <-
           {:post_id,
            RecommendationMemberIdentity.resolve(workspace, profile.user_id, post_source)} do
      exclude_ref = parse_exclude_slack_ref(exclude_url)

      formatted =
        format_slack_matches(
          matches,
          workspace_id,
          exclude_ref,
          provider_user_id: pinned_identity["provider_user_id"]
        )

      raw_count = length(matches)
      duration_ms = max(SystemsClock.monotonic_time(:millisecond) - started_ms, 0)

      {:slack_search_result, formatted,
       %{
         outcome: "ok",
         raw_matches: raw_count,
         kept_matches: length(formatted),
         duration_ms: duration_ms
       }}
    else
      {stage, _reason} ->
        outcome =
          case stage do
            :query -> "invalid_query"
            :pre_auth -> "source_disabled"
            :search -> "search_error"
            :post_auth -> "revoked_mid_request"
            :post_id -> "rebound_mid_request"
          end

        duration_ms = max(SystemsClock.monotonic_time(:millisecond) - started_ms, 0)
        {:slack_search_result, [], %{outcome: outcome, duration_ms: duration_ms}}
    end
  end

  defp runtime_slack_search(_workspace, _profile, _grant, _query, _exclude_url) do
    {:slack_search_result, [], %{outcome: "no_grant", duration_ms: 0}}
  end

  defp prepare_replay_slack_corpus(kase, exclude_ref, now_unix) when is_map(kase) do
    slack_section = if is_map(kase["slack"]), do: kase["slack"], else: %{}

    docs =
      for search <- List.wrap(slack_section["search"]),
          is_map(search),
          match <- List.wrap(search["matches"]),
          is_map(match),
          within_replay_now?(match, now_unix),
          not excluded_slack_match?(match, exclude_ref) do
        combined =
          [
            safe_slack_match_body(match, nil, nil),
            safe_slack_neighbor_text(match, "previous", nil, nil, exclude_ref, now_unix),
            safe_slack_neighbor_text(match, "next", nil, nil, exclude_ref, now_unix)
          ]
          |> Enum.reject(&(&1 == ""))
          |> Enum.join("\n")

        %{
          "text" => combined,
          "match" => match,
          "channel_down" => slack_channel_name_down(match),
          "ts_float" => slack_item_unix(match) || 0.0
        }
      end

    {docs, build_doc_index(docs)}
  end

  defp prepare_replay_slack_corpus(_kase, _exclude_ref, _now_unix),
    do: {[], build_doc_index([])}

  defp replay_slack_search(
         recorded_searches,
         corpus_docs,
         corpus_index,
         query,
         exclude_ref,
         now_unix
       ) do
    with {:ok, canonical} <- parse_slack_search_query(query) do
      query_down = String.downcase(canonical)
      query_tokens = tokens(canonical)
      {channel_filters, remainder} = parse_slack_channel_filters(canonical)

      {any_hit?, recorded_matches} =
        Enum.reduce(recorded_searches, {false, []}, fn entry, {hit_acc, acc} ->
          if is_map(entry) and recorded_slack_entry_hit?(entry, query_down, query_tokens) do
            raw_list =
              cond do
                is_list(entry["matches"]) -> entry["matches"]
                is_list(entry["results"]) -> entry["results"]
                true -> []
              end

            {true, acc ++ raw_list}
          else
            {hit_acc, acc}
          end
        end)

      results =
        if any_hit? do
          recorded_matches
          |> Enum.filter(&is_map/1)
          |> Enum.filter(&within_replay_now?(&1, now_unix))
          |> Enum.reject(&excluded_slack_match?(&1, exclude_ref))
          |> filter_slack_channel_matches(channel_filters)
          |> Enum.sort_by(&(slack_item_unix(&1) || 0.0), :desc)
        else
          search_replay_slack_corpus(corpus_docs, corpus_index, channel_filters, remainder)
        end

      format_slack_matches(results, nil, exclude_ref, now_unix: now_unix)
    else
      _ -> []
    end
  end

  defp recorded_slack_entry_hit?(entry, query_down, query_tokens) do
    triggers =
      case entry["match"] do
        list when is_list(list) -> list
        s when is_binary(s) -> [s]
        _ -> []
      end

    Enum.any?(triggers, fn
      trigger when is_binary(trigger) ->
        t = String.downcase(String.trim(trigger))
        t != "" and (String.contains?(query_down, t) or t in query_tokens)

      _ ->
        false
    end)
  end

  defp parse_slack_channel_filters(query) do
    filters =
      @slack_in_channel_re
      |> Regex.scan(query, capture: :all_but_first)
      |> List.flatten()
      |> Enum.map(&String.downcase/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    remainder =
      query
      |> String.replace(@slack_in_channel_re, " ")
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()
      |> String.replace(~r/^[,.;:!?()\[\]{}"'`\s]+|[,.;:!?()\[\]{}"'`\s]+$/u, "")
      |> String.trim()

    {filters, remainder}
  end

  defp filter_slack_channel_matches(matches, []), do: matches

  defp filter_slack_channel_matches(matches, channel_filters) do
    Enum.filter(matches, fn match ->
      slack_channel_name_down(match) in channel_filters
    end)
  end

  defp search_replay_slack_corpus([], _corpus_index, _channel_filters, _remainder), do: []

  defp search_replay_slack_corpus(corpus_docs, corpus_index, channel_filters, remainder) do
    scoped =
      if channel_filters == [] do
        corpus_docs
      else
        Enum.filter(corpus_docs, &(&1["channel_down"] in channel_filters))
      end

    matched =
      if remainder == "" do
        scoped
      else
        search_opts = if channel_filters == [], do: [doc_index: corpus_index], else: []
        search_documents(scoped, remainder, max(length(scoped), 1), search_opts)
      end

    matched
    |> Enum.sort_by(& &1["ts_float"], :desc)
    |> Enum.map(& &1["match"])
    |> Enum.uniq_by(&slack_dedup_key/1)
  end

  defp format_slack_matches(matches, workspace_id, exclude_ref, opts) when is_list(matches) do
    provider_user_id = Keyword.get(opts, :provider_user_id)
    now_unix = Keyword.get(opts, :now_unix)

    matches
    |> Enum.filter(&is_map/1)
    |> Enum.filter(&within_replay_now?(&1, now_unix))
    |> Enum.reject(&excluded_slack_match?(&1, exclude_ref))
    |> Enum.uniq_by(&slack_dedup_key/1)
    |> Enum.flat_map(
      &safe_format_slack_match(&1, workspace_id, provider_user_id, exclude_ref, now_unix)
    )
    |> Enum.take(@max_matches_per_query)
  end

  defp format_slack_matches(_other, _workspace_id, _exclude_ref, _opts), do: []

  defp safe_format_slack_match(match, workspace_id, provider_user_id, exclude_ref, now_unix) do
    format_slack_match(match, workspace_id, provider_user_id, exclude_ref, now_unix)
  rescue
    _ -> []
  end

  defp format_slack_match(match, workspace_id, provider_user_id, exclude_ref, now_unix) do
    body =
      match
      |> slack_match_body(workspace_id, provider_user_id)
      |> slice_utf8(@max_snippet_bytes)

    context =
      format_slack_neighbors(match, workspace_id, provider_user_id, exclude_ref, now_unix)

    if body == "" and context == [] do
      []
    else
      url =
        case verified_slack_permalink(match["permalink"] || match["url"]) do
          {:ok, %{url: verified}} -> verified
          :error -> nil
        end

      [
        %{
          "channel" => slack_channel_label(match),
          "author" => slack_author_label(match, workspace_id),
          "at" => slack_ts_to_iso(match["ts"] || match["at"]),
          "url" => url,
          "text" => body,
          "context" => context
        }
        |> Enum.reject(fn {_k, v} -> v in [nil, "", []] end)
        |> Map.new()
      ]
    end
  end

  defp slack_channel_map(match) when is_map(match) do
    if is_map(match["channel"]), do: match["channel"], else: %{}
  end

  defp slack_channel_map(_match), do: %{}

  defp slack_channel_name_down(match) do
    case slack_channel_map(match)["name"] do
      name when is_binary(name) -> String.downcase(String.trim(name))
      _ -> ""
    end
  end

  defp slack_channel_label(match) do
    channel = slack_channel_map(match)
    channel_id = channel["id"]
    raw_name = channel["name"]

    cond do
      channel["is_im"] == true ->
        "DM"

      channel["is_mpim"] == true ->
        "group-dm"

      SlackLocalMirror.valid_channel_name?(channel_id, raw_name) ->
        "#" <> String.trim(raw_name)

      true ->
        nil
    end
  end

  defp slack_author_label(match, workspace_id) when is_map(match) do
    raw =
      case match["username"] || match["author"] do
        name when is_binary(name) -> valid_slack_display_label(name)
        _ -> nil
      end

    raw ||
      case SlackLocalMirror.cached_user_name(workspace_id, match["user"]) do
        {:ok, name} -> valid_slack_display_label(name)
        :miss -> nil
      end
  end

  defp slack_author_label(_match, _workspace_id), do: nil

  defp valid_slack_display_label(name) when is_binary(name) do
    trimmed = String.trim(name)

    if trimmed == "" or slack_raw_id?(trimmed) do
      nil
    else
      cleaned =
        trimmed
        |> scrub_raw_slack_ids_outside_urls()
        |> String.replace(~r/\s+/u, " ")
        |> String.trim()

      if cleaned in ["", "@teammate", "#channel"], do: nil, else: cleaned
    end
  end

  defp valid_slack_display_label(_name), do: nil

  defp display_research_query("slack_search", query) when is_binary(query) do
    scrub_raw_slack_ids_outside_urls(query)
  end

  defp display_research_query(_source, query), do: query

  defp slack_raw_id?(value) when is_binary(value) do
    stripped = value |> String.trim() |> String.trim_leading("#") |> String.trim_leading("@")
    Regex.match?(@slack_id_re, stripped) or Regex.match?(~r/^[CDGWU]\d[A-Z0-9]{5,}$/, stripped)
  end

  defp slack_raw_id?(_other), do: false

  defp safe_slack_match_body(match, workspace_id, provider_user_id) do
    slack_match_body(match, workspace_id, provider_user_id)
  rescue
    _ -> ""
  end

  defp slack_match_body(match, workspace_id, provider_user_id) do
    main = clean_slack_text(match["text"], workspace_id, provider_user_id)

    attachments =
      extract_slack_attachment_texts(match["attachments"], workspace_id, provider_user_id)

    blocks = extract_slack_block_texts(match["blocks"], workspace_id, provider_user_id)

    ([main] ++ attachments ++ blocks)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.join("\n")
  end

  defp extract_slack_attachment_texts(attachments, workspace_id, provider_user_id)
       when is_list(attachments) do
    attachments
    |> Enum.filter(&is_map/1)
    |> Enum.take(4)
    |> Enum.flat_map(fn att ->
      fields =
        att["fields"]
        |> List.wrap()
        |> Enum.filter(&is_map/1)
        |> Enum.take(6)
        |> Enum.map(fn field ->
          t = clean_slack_text(field["title"], workspace_id, provider_user_id)
          v = clean_slack_text(field["value"], workspace_id, provider_user_id)

          cond do
            t != "" and v != "" -> "#{t}: #{v}"
            v != "" -> v
            true -> t
          end
        end)

      primary =
        [att["pretext"], att["title"], att["text"]]
        |> Enum.map(&clean_slack_text(&1, workspace_id, provider_user_id))
        |> Kernel.++(fields)
        |> Enum.reject(&(&1 == ""))

      if primary != [] do
        primary
      else
        case clean_slack_text(att["fallback"], workspace_id, provider_user_id) do
          "" -> []
          fb -> [fb]
        end
      end
    end)
  end

  defp extract_slack_attachment_texts(_other, _workspace_id, _provider_user_id), do: []

  defp extract_slack_block_texts(blocks, workspace_id, provider_user_id) when is_list(blocks) do
    blocks
    |> Enum.filter(&is_map/1)
    |> Enum.take(8)
    |> Enum.flat_map(fn block ->
      direct =
        case block["text"] do
          %{"text" => t} when is_binary(t) ->
            [clean_slack_text(t, workspace_id, provider_user_id)]

          t when is_binary(t) ->
            [clean_slack_text(t, workspace_id, provider_user_id)]

          _ ->
            []
        end

      fields =
        block["fields"]
        |> List.wrap()
        |> Enum.filter(&is_map/1)
        |> Enum.take(6)
        |> Enum.map(fn field ->
          clean_slack_text(field["text"], workspace_id, provider_user_id)
        end)

      elements =
        block["elements"]
        |> List.wrap()
        |> Enum.filter(&is_map/1)
        |> Enum.take(6)
        |> Enum.flat_map(&extract_slack_element_texts(&1, workspace_id, provider_user_id))

      (direct ++ fields ++ elements) |> Enum.reject(&(&1 == ""))
    end)
  end

  defp extract_slack_block_texts(_other, _workspace_id, _provider_user_id), do: []

  defp extract_slack_element_texts(%{"text" => t}, workspace_id, provider_user_id)
       when is_binary(t) do
    case clean_slack_text(t, workspace_id, provider_user_id) do
      "" -> []
      clean -> [clean]
    end
  end

  defp extract_slack_element_texts(%{"text" => %{"text" => t}}, workspace_id, provider_user_id)
       when is_binary(t) do
    case clean_slack_text(t, workspace_id, provider_user_id) do
      "" -> []
      clean -> [clean]
    end
  end

  defp extract_slack_element_texts(%{"elements" => nested}, workspace_id, provider_user_id)
       when is_list(nested) do
    nested
    |> Enum.filter(&is_map/1)
    |> Enum.take(12)
    |> Enum.flat_map(fn
      %{"text" => t} when is_binary(t) -> [t]
      _ -> []
    end)
    |> Enum.join("")
    |> clean_slack_text(workspace_id, provider_user_id)
    |> case do
      "" -> []
      clean -> [clean]
    end
  end

  defp extract_slack_element_texts(_other, _workspace_id, _provider_user_id), do: []

  defp format_slack_neighbors(match, workspace_id, provider_user_id, exclude_ref, now_unix) do
    parent_channel_id = slack_match_channel_id(match)

    for {key, tag} <- [{"previous", "prev"}, {"next", "next"}],
        %{} = neighbor <- [match[key]],
        within_replay_now?(neighbor, now_unix),
        not excluded_slack_match?(neighbor, exclude_ref, parent_channel_id),
        text = slack_neighbor_text(neighbor, workspace_id, provider_user_id),
        text != "" do
      author = slack_author_label(neighbor, workspace_id)
      prefix = if is_binary(author), do: "[#{tag}] #{author}: ", else: "[#{tag}] "
      slice_utf8(prefix <> text, @max_slack_neighbor_bytes)
    end
  end

  defp safe_slack_neighbor_text(match, key, workspace_id, provider_user_id, exclude_ref, now_unix) do
    parent_channel_id = slack_match_channel_id(match)

    case match[key] do
      %{} = neighbor ->
        if within_replay_now?(neighbor, now_unix) and
             not excluded_slack_match?(neighbor, exclude_ref, parent_channel_id) do
          slack_neighbor_text(neighbor, workspace_id, provider_user_id)
        else
          ""
        end

      _ ->
        ""
    end
  rescue
    _ -> ""
  end

  defp slack_neighbor_text(%{} = neighbor, workspace_id, provider_user_id) do
    slack_match_body(neighbor, workspace_id, provider_user_id)
  end

  defp clean_slack_text(text, workspace_id, provider_user_id) when is_binary(text) do
    text
    |> then(fn s ->
      Regex.replace(~r/<#([CDGW][A-Z0-9]+)\|([^>]+)>/, s, fn _, ch_id, label ->
        clean_channel_mention(ch_id, label, workspace_id, provider_user_id)
      end)
    end)
    |> then(fn s ->
      Regex.replace(~r/<#([CDGW][A-Z0-9]+)>/, s, fn _, ch_id ->
        clean_channel_mention(ch_id, nil, workspace_id, provider_user_id)
      end)
    end)
    |> then(fn s ->
      Regex.replace(~r/<@([UW][A-Z0-9]+)\|([^>]+)>/, s, fn _, uid, label ->
        clean_user_mention(uid, label, workspace_id)
      end)
    end)
    |> then(fn s ->
      Regex.replace(~r/<@([UW][A-Z0-9]+)>/, s, fn _, uid ->
        clean_user_mention(uid, nil, workspace_id)
      end)
    end)
    |> then(fn s ->
      Regex.replace(~r/<!(?:here|channel|everyone)(?:\|[^>]+)?>/, s, fn
        "<!here" <> _ -> "@here"
        "<!channel" <> _ -> "@channel"
        _ -> "@everyone"
      end)
    end)
    |> then(fn s ->
      Regex.replace(~r/<!subteam\^[A-Z0-9]+\|([^>]+)>/, s, fn _, label ->
        case valid_slack_display_label(label) do
          nil -> "@group"
          clean -> clean
        end
      end)
    end)
    |> then(&Regex.replace(~r/<!subteam\^[A-Z0-9]+>/, &1, "@group"))
    |> then(fn s ->
      Regex.replace(~r/<(https?:\/\/[^|>]+)\|([^>]+)>/, s, fn _, url, label ->
        if String.trim(label) == String.trim(url), do: url, else: "#{label} (#{url})"
      end)
    end)
    |> then(&Regex.replace(~r/<(https?:\/\/[^>]+)>/, &1, "\\1"))
    |> scrub_raw_slack_ids_outside_urls()
    |> String.replace(~r/[ \t]+/u, " ")
    |> String.replace(~r/\n{3,}/u, "\n\n")
    |> String.trim()
  end

  defp clean_slack_text(_other, _workspace_id, _provider_user_id), do: ""

  defp clean_channel_mention(channel_id, label, workspace_id, provider_user_id) do
    cond do
      is_binary(label) and SlackLocalMirror.valid_channel_name?(channel_id, label) and
          not slack_raw_id?(label) ->
        "#" <> String.trim_leading(String.trim(label), "#")

      true ->
        case SlackLocalMirror.cached_channel_name(workspace_id, provider_user_id, channel_id) do
          {:ok, name} when is_binary(name) ->
            if SlackLocalMirror.valid_channel_name?(channel_id, name) and not slack_raw_id?(name),
              do: "#" <> String.trim(name),
              else: "#channel"

          _ ->
            "#channel"
        end
    end
  end

  defp clean_user_mention(user_id, label, workspace_id) do
    case valid_slack_display_label(label) do
      clean when is_binary(clean) ->
        "@" <> String.trim_leading(clean, "@")

      nil ->
        case SlackLocalMirror.cached_user_name(workspace_id, user_id) do
          {:ok, name} when is_binary(name) ->
            case valid_slack_display_label(name) do
              nil -> "@teammate"
              clean -> "@" <> String.trim_leading(clean, "@")
            end

          _ ->
            "@teammate"
        end
    end
  end

  defp scrub_raw_slack_ids_outside_urls(text) when is_binary(text) do
    @url_token_re
    |> Regex.split(text, include_captures: true)
    |> Enum.map_join("", fn segment ->
      if Regex.match?(@url_token_re, segment) do
        segment
      else
        segment
        |> String.replace(~r/#[CDGW][A-Z0-9]{6,}\b/, "#channel")
        |> String.replace(~r/@[UW][A-Z0-9]{6,}\b/, "@teammate")
        |> String.replace(
          ~r/(?<![A-Za-z0-9_\/-])(?=[CDGW][A-Z0-9]{7,}\b)(?=[A-Z0-9]*\d)[CDGW][A-Z0-9]{7,}\b/,
          "#channel"
        )
        |> String.replace(
          ~r/(?<![A-Za-z0-9_\/-])(?=[UW][A-Z0-9]{7,}\b)(?=[A-Z0-9]*\d)[UW][A-Z0-9]{7,}\b/,
          "@teammate"
        )
      end
    end)
  end

  defp slack_ts_to_iso(ts) when is_binary(ts) do
    case parse_slack_timestamp_unix(ts) do
      nil ->
        nil

      secs ->
        trimmed = String.trim(ts)

        case DateTime.from_iso8601(trimmed) do
          {:ok, _dt, _offset} ->
            trimmed

          _ ->
            case DateTime.from_unix(trunc(secs), :second) do
              {:ok, dt} -> DateTime.to_iso8601(dt)
              {:error, _} -> nil
            end
        end
    end
  end

  defp slack_ts_to_iso(_other), do: nil

  defp within_replay_now?(_item, nil), do: true

  defp within_replay_now?(item, now_unix) when is_map(item) and is_number(now_unix) do
    case slack_item_unix(item) do
      nil -> true
      secs -> secs <= now_unix
    end
  end

  defp within_replay_now?(_item, _now_unix), do: true

  defp slack_item_unix(item) when is_map(item) do
    parse_slack_timestamp_unix(item["ts"]) || parse_slack_timestamp_unix(item["at"])
  end

  defp slack_item_unix(_item), do: nil

  defp parse_slack_timestamp_unix(value) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed == "" do
      nil
    else
      case DateTime.from_iso8601(trimmed) do
        {:ok, dt, _offset} ->
          DateTime.to_unix(dt, :microsecond) / 1_000_000

        _ ->
          case Float.parse(trimmed) do
            {secs, ""} when secs > 0 -> secs
            _ -> nil
          end
      end
    end
  end

  defp parse_slack_timestamp_unix(_value), do: nil

  defp verified_slack_permalink(url) when is_binary(url) do
    trimmed = String.trim(url)

    if trimmed == "" or Regex.match?(~r/[\s\x00-\x1F\x7F]/u, trimmed) do
      :error
    else
      uri = URI.parse(trimmed)
      host = if is_binary(uri.host), do: String.downcase(uri.host), else: ""

      with "https" <- uri.scheme,
           nil <- uri.userinfo,
           true <- uri.port in [nil, 443],
           true <- Regex.match?(@slack_host_re, host),
           path when is_binary(path) <- uri.path,
           [_, channel_id, digits] <- Regex.run(@slack_permalink_path_re, path),
           ts_key when not is_nil(ts_key) <- slack_permalink_digits_to_ts_key(digits) do
        {:ok, %{url: trimmed, channel_id: channel_id, ts_key: ts_key}}
      else
        _ -> :error
      end
    end
  end

  defp verified_slack_permalink(_other), do: :error

  defp slack_permalink_digits_to_ts_key(digits)
       when is_binary(digits) and byte_size(digits) >= 10 do
    sec = String.slice(digits, 0, 10)
    frac = digits |> String.slice(10..-1//1) |> String.pad_trailing(6, "0") |> String.slice(0, 6)
    {sec, frac}
  end

  defp slack_permalink_digits_to_ts_key(_other), do: nil

  defp slack_ts_key(ts) when is_binary(ts) do
    case String.split(String.trim(ts), ".", parts: 2) do
      [sec] ->
        if Regex.match?(~r/^\d{10}$/, sec), do: {sec, "000000"}, else: nil

      [sec, frac] ->
        if Regex.match?(~r/^\d{10}$/, sec) and Regex.match?(~r/^\d{1,6}$/, frac),
          do: {sec, String.pad_trailing(frac, 6, "0")},
          else: nil

      _ ->
        nil
    end
  end

  defp slack_ts_key(_other), do: nil

  defp parse_exclude_slack_ref(url) when is_binary(url) do
    trimmed = String.trim(url)

    identity =
      case verified_slack_permalink(trimmed) do
        {:ok, %{channel_id: ch, ts_key: ts_key}} -> {ch, ts_key}
        :error -> nil
      end

    %{raw: trimmed, identity: identity}
  end

  defp parse_exclude_slack_ref(_other), do: %{raw: nil, identity: nil}

  defp slack_match_channel_id(match) when is_map(match) do
    channel_id =
      case slack_channel_map(match)["id"] do
        id when is_binary(id) and id != "" -> id
        _ -> nil
      end

    channel_id ||
      case verified_slack_permalink(match["permalink"] || match["url"]) do
        {:ok, %{channel_id: ch}} -> ch
        :error -> nil
      end
  end

  defp slack_match_channel_id(_other), do: nil

  defp slack_message_identity(item, fallback_channel_id \\ nil)

  defp slack_message_identity(item, fallback_channel_id) when is_map(item) do
    case verified_slack_permalink(item["permalink"] || item["url"]) do
      {:ok, %{channel_id: ch, ts_key: ts_key}} ->
        {ch, ts_key}

      :error ->
        ch =
          case slack_channel_map(item)["id"] do
            id when is_binary(id) and id != "" -> id
            _ -> fallback_channel_id
          end

        ts_key = slack_ts_key(item["ts"])
        if is_binary(ch) and ch != "" and not is_nil(ts_key), do: {ch, ts_key}, else: nil
    end
  end

  defp slack_message_identity(_item, _fallback_channel_id), do: nil

  defp excluded_slack_match?(item, exclude_ref, fallback_channel_id \\ nil)

  defp excluded_slack_match?(item, %{raw: raw, identity: exclude_identity}, fallback_channel_id)
       when is_map(item) do
    raw_match? =
      is_binary(raw) and raw != "" and
        ((is_binary(item["permalink"]) and String.trim(item["permalink"]) == raw) or
           (is_binary(item["url"]) and String.trim(item["url"]) == raw))

    id_match? =
      not is_nil(exclude_identity) and
        slack_message_identity(item, fallback_channel_id) == exclude_identity

    raw_match? or id_match?
  end

  defp excluded_slack_match?(_item, _exclude_ref, _fallback_channel_id), do: false

  defp slack_dedup_key(item) when is_map(item) do
    case slack_message_identity(item) do
      nil ->
        case verified_slack_permalink(item["permalink"] || item["url"]) do
          {:ok, %{url: verified}} -> {:url, verified}
          :error -> {:fallback, slack_channel_map(item)["id"], item["ts"], item["text"]}
        end

      identity ->
        {:slack, identity}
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

  defp replay_github_issue(recorded, query) do
    with {:ok, _canonical, {owner, repo, number}} <- parse_github_issue_query(query) do
      repo_down = String.downcase("#{owner}/#{repo}")
      num_str = to_string(number)

      recorded
      |> Enum.find_value([], fn entry ->
        entry_repo = String.downcase(to_string(entry["repo"] || ""))
        entry_num = to_string(entry["number"] || "")

        if entry_repo == repo_down and entry_num == num_str do
          obj = Map.get(entry, "issue") || Map.get(entry, "pull_request") || entry
          comments = List.wrap(entry["recent_comments"] || entry["comments_list"])
          truncated? = entry["comments_truncated"] == true
          [format_github_issue(obj, comments, truncated?)]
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

  defp format_github_issue(obj, comments, comments_truncated?) do
    pr? = Map.has_key?(obj, "merged") or is_map(obj["pull_request"])
    merged_at = obj["merged_at"] || get_in(obj, ["pull_request", "merged_at"])
    raw_body = obj["body"] |> to_string() |> String.trim()
    body = slice_utf8(raw_body, @max_github_issue_body_bytes)
    body_truncated? = byte_size(raw_body) > byte_size(body)

    valid_comments = Enum.filter(comments, &is_map/1)

    recent_comments =
      valid_comments
      |> Enum.take(-@max_github_issue_comments)
      |> Enum.map(fn comment ->
        %{
          "author" => get_in(comment, ["user", "login"]) || comment["author"],
          "bot" =>
            if(get_in(comment, ["user", "type"]) == "Bot" or comment["bot"] == true, do: true),
          "created_at" => comment["created_at"],
          "body" =>
            comment["body"]
            |> to_string()
            |> String.trim()
            |> slice_utf8(@max_github_comment_bytes)
        }
        |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
        |> Map.new()
      end)

    total_comments =
      cond do
        is_integer(obj["comments"]) and obj["comments"] >= 0 -> obj["comments"]
        is_integer(obj["comments_count"]) and obj["comments_count"] >= 0 -> obj["comments_count"]
        true -> nil
      end

    truncated_comments? =
      comments_truncated? or length(valid_comments) > @max_github_issue_comments or
        (is_integer(total_comments) and total_comments > length(recent_comments))

    assignees = github_issue_assignees(obj)

    %{
      "kind" => if(pr?, do: "github_pull_request", else: "github_issue"),
      "url" => obj["html_url"] || obj["url"],
      "title" => slice_utf8(to_string(obj["title"] || ""), 200),
      "state" => obj["state"],
      "merged" =>
        if(pr? and (is_boolean(obj["merged"]) or is_binary(merged_at)),
          do: obj["merged"] == true or is_binary(merged_at)
        ),
      "draft" => if(Map.has_key?(obj, "draft"), do: obj["draft"] == true),
      "author" => get_in(obj, ["user", "login"]) || obj["author"],
      "assignees" => assignees,
      "head_sha" => get_in(obj, ["head", "sha"]) || obj["head_sha"],
      "comments_count" => total_comments,
      "review_comments" =>
        if(is_integer(obj["review_comments"]) and obj["review_comments"] >= 0,
          do: obj["review_comments"]
        ),
      "changed_files" =>
        if(is_integer(obj["changed_files"]) and obj["changed_files"] >= 0,
          do: obj["changed_files"]
        ),
      "merged_at" => merged_at,
      "closed_at" => obj["closed_at"],
      "updated_at" => obj["updated_at"],
      "body" => body,
      "body_truncated" => if(body_truncated?, do: true),
      "recent_comments" => recent_comments,
      "comments_truncated" => if(truncated_comments?, do: true)
    }
    |> Enum.reject(fn {_k, v} -> v in [nil, "", []] end)
    |> Map.new()
  end

  defp github_issue_assignees(obj) when is_map(obj) do
    from_list =
      case obj["assignees"] do
        list when is_list(list) ->
          list
          |> Enum.map(fn
            %{"login" => login} when is_binary(login) -> String.trim(login)
            login when is_binary(login) -> String.trim(login)
            _ -> nil
          end)
          |> Enum.reject(&(&1 in [nil, ""]))
          |> Enum.uniq()

        _ ->
          []
      end

    if from_list != [] do
      from_list
    else
      case get_in(obj, ["assignee", "login"]) || obj["assignee_login"] do
        login when is_binary(login) ->
          trimmed = String.trim(login)
          if trimmed != "", do: [trimmed], else: []

        _ ->
          []
      end
    end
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
            ~r/^([A-Za-z0-9_.-]{1,100})\/([A-Za-z0-9_.-]{1,100})#([1-9]\d{0,19})$/,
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

  @doc false
  def parse_github_issue_query(query) when is_binary(query) do
    trimmed = String.trim(query)

    cond do
      match =
          Regex.run(
            ~r/^([A-Za-z0-9_.-]{1,100})\/([A-Za-z0-9_.-]{1,100})#([1-9]\d{0,19})$/,
            trimmed
          ) ->
        [_, owner, repo, number] = match

        if owner not in [".", ".."] and repo not in [".", ".."],
          do: {:ok, "#{owner}/#{repo}##{number}", {owner, repo, number}},
          else: :error

      match =
          Regex.run(
            ~r/^https:\/\/github\.com\/([A-Za-z0-9_.-]{1,100})\/([A-Za-z0-9_.-]{1,100})\/(?:pull|issues)\/([1-9]\d{0,19})(?:[\/?#].*)?$/,
            trimmed
          ) ->
        [_, owner, repo, number] = match

        if owner not in [".", ".."] and repo not in [".", ".."],
          do: {:ok, "#{owner}/#{repo}##{number}", {owner, repo, number}},
          else: :error

      true ->
        :error
    end
  end

  def parse_github_issue_query(_), do: :error

  @doc false
  def parse_slack_search_query(query) when is_binary(query) do
    clean =
      query
      |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()
      |> String.slice(0, @max_slack_query_chars)
      |> String.trim()

    if clean != "", do: {:ok, clean}, else: :error
  end

  def parse_slack_search_query(_), do: :error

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

  defp bound_findings([], _), do: []

  defp bound_findings(findings, max_bytes) do
    # Pay for the array delimiters and each separator before splitting the budget.
    available = max_bytes - length(findings) - 1

    findings
    |> Enum.with_index()
    |> Enum.sort_by(fn {entry, _} -> byte_size(Jason.encode!(entry)) end)
    |> Enum.map_reduce({length(findings), available}, fn {entry, index}, {left, bytes} ->
      # Small results return unused space to the remaining queries.
      kept = trim_finding(entry, div(bytes, left))
      {{index, kept}, {left - 1, bytes - byte_size(Jason.encode!(kept))}}
    end)
    |> elem(0)
    |> Enum.sort()
    |> Enum.map(&elem(&1, 1))
    |> Enum.reject(&is_nil/1)
  end

  defp trim_finding(entry, budget) do
    cond do
      byte_size(Jason.encode!(entry)) <= budget ->
        entry

      byte_size(Jason.encode!(%{entry | "matches" => []})) > budget ->
        nil

      true ->
        empty = %{entry | "matches" => []}
        bytes = budget - byte_size(Jason.encode!(empty))
        matches = bound_items(entry["matches"], bytes - length(entry["matches"]) + 1)

        case {matches, entry["matches"]} do
          {[], [first | _]} ->
            field = Enum.find(~w(text snippet excerpt body title), &is_binary(first[&1]))

            if field do
              trimmed = first |> Map.put(field, "") |> Map.put("truncated", true)
              room = bytes - byte_size(Jason.encode!(trimmed))

              if room > 0,
                do: %{
                  entry
                  | "matches" => [Map.put(trimmed, field, fit_text(first[field], room))]
                },
                else: empty
            else
              empty
            end

          _ ->
            %{entry | "matches" => matches}
        end
    end
  end

  defp strip_urls(text) when is_binary(text) do
    text
    |> String.replace(~r/https?:\/\/[^\s<>\]\)"'）】，。；、|]+/iu, " ")
    |> String.replace(~r/mailto:[^\s<>\]\)"'）】，。；、|]+/iu, " ")
  end

  defp strip_urls(_other), do: ""

  defp slice_utf8(text, max_bytes), do: Comma.ProactiveText.slice_utf8(text, max_bytes)
end
