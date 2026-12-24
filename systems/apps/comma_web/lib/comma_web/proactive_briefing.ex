defmodule CommaWeb.ProactiveBriefing do
  @moduledoc """
  Plans bounded reads for screening. Direct Home reuses the final message and
  grounds an optional reply draft. Other handoffs can request a brief
  with reads that screening did not perform.
  """

  require Logger

  alias Comma.ProviderDisplay

  alias CommaWeb.{
    ProactiveCheck,
    ProactiveDirectHome,
    ProactiveResearch,
    ProactiveTrust,
    RecommendationMemberRead,
    RecommendationOAuthSource,
    RecommendationRenderer,
    SlackWebAPI
  }

  alias SalixAgent.ModelChoice

  @gather_timeout_ms 6_000
  @slack_timeout_ms 4_000
  @brief_timeout_ms 15_000
  # With less time than this (`:time_left_ms`) a step does not start and the
  # screening's message is sent.
  @min_gather_ms 3_000
  @min_brief_ms 5_000
  @thread_limit 50
  @thread_max_bytes 6_000
  @max_message_chars 900
  @max_slack_draft_chars 180
  @max_gmail_draft_chars 500
  @max_github_issues 2
  @max_research_queries 3
  @sender_display_slice_limit 160

  @slack_host_re ~r/^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+slack\.com$/i
  @slack_archive_path_re ~r</archives/([CDG][A-Z0-9]+)/p(\d+)(?:$|[/?#])>
  @slack_thread_ts_re ~r/^\d+\.\d{1,9}$/
  @github_issue_re ~r/https:\/\/github\.com\/([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)\/(?:issues|pull)\/(\d+)/i
  @any_url_re ~r/https?:\/\/(?:[^\s<>\]\)\("'）】，。；、|]+|\([^\s<>\]\)\("'）】，。；、|]*\))+/iu
  @comma_marker_re ~r/\{comma:[^}]*(?:\}|$)/iu
  @slack_markup_re ~r/<@[UW][A-Z0-9]{7,}(?:\|[^>]*)?>|<#[CGD][A-Z0-9]{7,}(?:\|[^>]*)?>/
  @raw_provider_id_re ~r/(?:<@[UW][A-Z0-9]{7,}(?:\|[^>]*)?>|<#[CGD][A-Z0-9]{7,}(?:\|[^>]*)?>|(?<![A-Za-z0-9_])(?:#[CDG]|@[UW])(?=[A-Z0-9]*\d)[A-Z0-9]{7,}(?![A-Z0-9_])|(?<![A-Za-z0-9_])[CDGWU](?=[A-Z0-9]*\d)[A-Z0-9]{7,}(?![A-Z0-9_])|(?<![A-Za-z0-9_])o[cu]_[A-Za-z0-9_-]{6,}(?![A-Z0-9_-]))/
  @control_re ~r/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F\p{Cf}\x{00AD}\x{034F}\x{115F}\x{1160}\x{17B4}\x{17B5}\x{180E}\x{3164}\x{FE00}-\x{FE0E}\x{FFA0}]+/u
  @placeholder_re ~r/\[(?:TODO|TBD|NAME|DATE|TIME|YOUR[ _-][^]]+|INSERT[^]]+|填[^]]+|待[^]]+)\]/iu
  @angle_mailbox_re ~r/^(?:"(?:[^"\\]|\\.)*"|[^<>,"]*)\s*<([A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})>\s*$/u
  @bare_mailbox_re ~r/^\s*([A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})\s*$/
  @via_group_relay_re ~r/\bvia\b.+<[^>]+>/iu
  @automated_gmail_local_re ~r/(?:^|[^a-z])(?:no[-_.]?reply|do[-_.]?not[-_.]?reply|mailer[-_.]?daemon|postmaster|bounces?|notifications?|alert(?:s|ing)?)(?:$|[^a-z])/iu
  @grounded_code_kinds MapSet.new(~w(sandbox_pr sandbox_repo new_station_task))

  @doc "Whether a decided matter is eligible for post-decision briefing enrichment."
  @spec eligible?(term(), term(), boolean()) :: boolean()
  def eligible?(item, message, direct_code? \\ false)

  def eligible?(item, message, false) when is_map(item) and is_binary(message) do
    role = item["role"] || get_in(item, ["assessment", "role"])
    members = [item | List.wrap(item["members"])]

    String.trim(message) != "" and
      item["decision"] in ~w(interrupt ask) and
      not ProactiveTrust.untrusted?(item) and
      not Enum.any?(members, &code_item?/1) and
      not Enum.any?(members, &prep_item?/1) and
      not Enum.any?(members, &(is_map(&1) and &1["relationship"] == "mentions_your_work")) and
      role != "someday"
  end

  def eligible?(_item, _message, _direct_code?), do: false

  @doc "Whether a decided matter may produce a server-grounded reply draft card."
  @spec reply_eligible?(term()) :: boolean()
  def reply_eligible?(item) when is_map(item) do
    role = item["role"] || get_in(item, ["assessment", "role"])

    item["decision"] in ~w(interrupt ask) and
      role == "act" and
      screening_complete?(item) and
      ProactiveDirectHome.card_allowed?(item) and
      case item["toolkit"] do
        "slack" -> true
        "gmail" -> is_binary(groundable_gmail_reply_mailbox(item))
        _ -> false
      end
  end

  def reply_eligible?(_item), do: false

  defp screening_complete?(item),
    do: Enum.all?(List.wrap(item["queryOutcomes"]), fn [_, _, status] -> status == "ok" end)

  @doc """
  Uses the final screening message and grounds its optional reply draft.
  Reuse completed file checks and skip individual reads already attempted.

  Returns `{message, evidence}` (falling back cleanly to the input `message`
  when enrichment is skipped, times out, or fails), or
  `{:withdraw, reason, evidence}` when deeper read-only evidence proves the
  matter is already resolved, taken over, or no longer needs owner action.
  """
  @spec enrich(map(), map(), map(), map(), String.t(), map(), keyword()) ::
          {String.t(), map()} | {:withdraw, String.t(), map()}
  def enrich(workspace, ctx, profile, item, message, evidence, opts \\ [])

  def enrich(workspace, ctx, profile, item, message, evidence, opts) do
    direct_code? = Keyword.get(opts, :direct_code?, false) == true
    model = Keyword.get(opts, :model)
    brief_fn = Keyword.get(opts, :brief_fn)

    cond do
      not eligible?(item, message, direct_code?) ->
        {message, evidence}

      verified_plan?(item, evidence) ->
        verified = [
          research: List.wrap(evidence["research"]),
          notebook: get_in(opts, [:owner_ctx, Access.key(:notebook)])
        ]

        {message, attach_reply_draft(evidence, item, item["replyDraft"], verified)}

      (is_function(brief_fn, 3) or ModelChoice.value?(model)) and
          time_left_ms(opts) >= @min_gather_ms + @min_brief_ms ->
        do_enrich(workspace, ctx, profile, item, message, evidence, opts)

      true ->
        {message, evidence}
    end
  rescue
    err ->
      Logger.warning("proactive_briefing enrich_failed error=#{inspect(err)}")
      {message, evidence}
  end

  # The caller's remaining time; `:infinity` sorts after every integer.
  defp time_left_ms(opts) do
    case Keyword.get(opts, :time_left_ms) do
      fun when is_function(fun, 0) -> fun.()
      _ -> :infinity
    end
  end

  defp gather_timeout_ms(opts) do
    limit = Keyword.get(opts, :gather_timeout_ms, @gather_timeout_ms)

    case time_left_ms(opts) do
      :infinity -> limit
      left -> limit |> min(left - @min_brief_ms) |> max(1)
    end
  end

  defp do_enrich(workspace, ctx, profile, item, message, evidence, opts) do
    case gather_material(workspace, ctx, profile, item, evidence, opts) do
      {:ok, %{thread: full_thread, research: fresh_research, thread_urls: thread_urls}} ->
        fresh_with_matches =
          fresh_research
          |> List.wrap()
          |> Enum.filter(&research_has_matches?/1)

        merged_research =
          merge_research(evidence["research"], full_thread, fresh_research, item)

        evidence =
          if merged_research != [],
            do: Map.put(evidence, "research", merged_research),
            else: evidence

        incomplete? = Enum.any?(fresh_research, &(&1["status"] not in [nil, "ok"]))
        reply_ok? = not incomplete? and reply_eligible?(item)
        continues = resolved_continues(item, opts)
        prior_target = Keyword.get(opts, :prior_target)

        has_context? =
          length(full_thread) >= 2 or
            fresh_research != [] or
            List.wrap(evidence["research"]) != [] or
            List.wrap(item["relatedContext"]) != [] or
            is_map(continues) or
            is_map(prior_target)

        if (incomplete? and item["queryOutcomes"] != nil) or (not reply_ok? and not has_context?) do
          {message, evidence}
        else
          input =
            build_brief_input(
              item,
              message,
              evidence,
              full_thread,
              reply_ok?,
              continues,
              prior_target
            )

          fresh_evidence? =
            screening_complete?(item) and
              not incomplete? and
              visible_fresh_evidence?(input, fresh_with_matches)

          now = Keyword.get(opts, :now_at) || SystemsClock.utc_now()
          locale = resolve_locale(profile, opts)

          case call_brief(workspace, profile, input, locale, now, opts) do
            {:ok, answer} ->
              case parse_brief_answer(answer, fresh_evidence?) do
                {:withdraw, reason, closes_prior?} ->
                  {:withdraw, reason, Map.put(evidence, "closes_prior", closes_prior?)}

                {:notify, raw_msg, reply_draft} ->
                  case finalize_message(
                         raw_msg,
                         item,
                         evidence,
                         merged_research,
                         thread_urls,
                         opts
                       ) do
                    {:ok, final_msg, verified_opts, matter} ->
                      draft = if reply_ok?, do: reply_draft
                      evidence = attach_reply_draft(evidence, matter, draft, verified_opts)
                      {final_msg, evidence}

                    :error ->
                      {message, evidence}
                  end

                :error ->
                  {message, evidence}
              end

            _ ->
              {message, evidence}
          end
        end

      {:error, _reason} ->
        {message, evidence}
    end
  end

  defp research_has_matches?(%{"matches" => [_ | _]}), do: true
  defp research_has_matches?(_entry), do: false

  defp visible_fresh_evidence?(input, fresh_with_matches) do
    full_thread_visible? = is_list(input["fullThread"]) and input["fullThread"] != []

    kept_research = List.wrap(input["research"])

    fresh_research_visible? =
      Enum.any?(fresh_with_matches, fn fresh ->
        Enum.any?(kept_research, fn kept ->
          kept == fresh or
            (research_has_matches?(kept) and kept["source"] == fresh["source"] and
               kept["query"] == fresh["query"])
        end)
      end)

    full_thread_visible? or fresh_research_visible?
  end

  defp call_brief(workspace, profile, input, locale, now, opts) do
    left_ms = time_left_ms(opts)

    case Keyword.get(opts, :brief_fn) do
      _any when left_ms < @min_brief_ms ->
        {:error, :out_of_time}

      fun when is_function(fun, 3) ->
        fun.(input, locale, now)

      _ ->
        model = Keyword.fetch!(opts, :model)
        timeout_ms = opts |> Keyword.get(:brief_timeout_ms, @brief_timeout_ms) |> min(left_ms)

        RecommendationRenderer.brief_reminder(workspace, model, profile, input, timeout_ms,
          locale: locale,
          now: now
        )
    end
  end

  defp gather_material(workspace, ctx, profile, item, evidence, opts) do
    run_fn =
      case Keyword.get(opts, :gather_fn) do
        fun when is_function(fun, 2) ->
          fn ->
            case fun.(item, evidence) do
              {:error, reason} ->
                {:error, reason}

              %{} = res ->
                {:ok,
                 %{
                   thread: List.wrap(res[:thread] || res["thread"]),
                   research: List.wrap(res[:research] || res["research"]),
                   thread_urls: List.wrap(res[:thread_urls] || res["thread_urls"])
                 }}

              _ ->
                {:ok, %{thread: [], research: [], thread_urls: []}}
            end
          end

        _ ->
          owner_ctx = Keyword.get(opts, :owner_ctx)
          snap = if is_map(owner_ctx), do: Map.get(owner_ctx, :research_snapshot), else: nil

          fn ->
            case delivery_thread(workspace, profile, item) do
              {:error, reason} when reason != :no_grant ->
                {:error, reason}

              result ->
                {full_thread, failures} =
                  case result do
                    {:ok, messages} -> {messages, []}
                    {:partial, messages} -> {[], partial_thread(item, messages)}
                    {:error, :no_grant} -> {[], [thread_error(item, :no_grant)]}
                  end

                thread_urls = collect_thread_urls(full_thread)
                queries = build_follow_up_queries(item, evidence, full_thread, profile)

                fresh_research =
                  if queries == [] do
                    []
                  else
                    try do
                      env =
                        ProactiveResearch.from_runtime(workspace, ctx, profile, item["url"], snap)

                      # Pass `:infinity` to inner `ProactiveResearch.run` so inner
                      # `async_stream` never `:kill_task`s an in-flight OAuth token
                      # refresh; the outer `SystemsClock.yield` + `Task.ignore` bounds
                      # caller wait without terminating the detached worker.
                      ProactiveResearch.run(queries, env,
                        timeout_ms: :infinity,
                        allowed_sources: ~w(memory pool github_issue slack_search)
                      )
                      |> Enum.filter(fn entry ->
                        entry["status"] != nil or research_has_matches?(entry)
                      end)
                    rescue
                      _ -> ProactiveResearch.failed_queries(queries, :unavailable)
                    end
                  end

                {:ok,
                 %{
                   thread: full_thread,
                   research: failures ++ fresh_research,
                   thread_urls: thread_urls
                 }}
            end
          end
      end

    run_bounded_gather(run_fn, gather_timeout_ms(opts))
  end

  @doc false
  def run_bounded_gather(fun, timeout_ms)
      when is_function(fun, 0) and is_integer(timeout_ms) and timeout_ms > 0 do
    case SystemsRuntime.Proc.whereis(CommaWeb.ProactiveEvidence.Tasks) do
      nil ->
        {:error, :supervisor_unavailable}

      _pid ->
        task =
          SystemsRuntime.TaskSupervisor.async_nolink(CommaWeb.ProactiveEvidence.Tasks, fun)

        case SystemsClock.yield(task, timeout_ms) || SystemsRuntime.Task.ignore(task) do
          {:ok, {:ok, %{} = res}} -> {:ok, res}
          {:ok, {:error, reason}} -> {:error, reason}
          {:ok, %{} = res} -> {:ok, res}
          nil -> {:error, :timeout}
          {:exit, _reason} -> {:error, :failed}
          _ -> {:error, :failed}
        end
    end
  end

  defp delivery_thread(workspace, profile, item) do
    if item["toolkit"] == "slack" and
         ["slack_thread", String.downcase(item["url"] || "")] not in attempted(item) do
      fetch_thread(item, slack_reader(workspace, profile, item))
    else
      {:ok, []}
    end
  end

  defp slack_reader(workspace, profile, item) do
    fn url ->
      case enabled_slack_source(profile, item) do
        nil ->
          {:error, :no_grant}

        source ->
          RecommendationOAuthSource.member_get(
            workspace,
            profile.user_id,
            source,
            url,
            RecommendationMemberRead.deadline(@slack_timeout_ms),
            retry: false
          )
      end
    end
  end

  defp fetch_thread(item, fetch) do
    with {:ok, %{channel: channel, thread_ts: thread_ts}} <- parse_slack_url(item["url"]),
         url =
           SlackWebAPI.url("conversations.replies", %{
             "channel" => channel,
             "ts" => thread_ts,
             "limit" => @thread_limit
           }),
         {:ok, %{"ok" => true, "messages" => messages} = page} when is_list(messages) <-
           fetch.(url) do
      cursor = get_in(page, ["response_metadata", "next_cursor"]) || page["next_cursor"]
      status = if page["has_more"] == true or cursor not in [nil, ""], do: :partial, else: :ok
      facts = Map.put(item["facts"] || %{}, "recipient", item["recipient"])
      {status, format_thread_messages(messages, facts)}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :slack_read_failed}
    end
  end

  @doc false
  def format_thread_messages(messages, facts) when is_list(messages) and is_map(facts) do
    user_names = if is_map(facts["userNames"]), do: facts["userNames"], else: %{}

    ids = for %{"user" => id} <- messages, is_binary(id) and id != "", uniq: true, do: id
    labels = ids |> Enum.with_index(1) |> Map.new()

    formatted =
      messages
      |> Enum.filter(&is_map/1)
      |> Enum.sort_by(&ts_sort_key(&1["ts"]))
      |> Enum.flat_map(fn msg ->
        raw_text =
          case String.trim(to_string(msg["text"] || "")) do
            "" -> media_placeholder(msg)
            text -> text
          end

        if raw_text == "" do
          []
        else
          speaker = thread_speaker(msg, facts["recipient"])
          fallback = if index = labels[msg["user"]], do: "#{speaker} #{index}", else: speaker
          author = Comma.ProactiveText.blank_to_nil(resolve_sender(msg, user_names)) || fallback
          clean = ProviderDisplay.humanize_text(raw_text, facts) |> clip_graphemes(320)

          [
            %{
              "ts" => to_string(msg["ts"] || ""),
              "author" => author,
              "speaker" => speaker,
              "text" => clean
            }
          ]
        end
      end)

    compress_thread(formatted, @thread_max_bytes)
  end

  def format_thread_messages(_messages, _facts), do: []

  defp compress_thread([], _max_bytes), do: []

  defp compress_thread(messages, max_bytes) do
    if byte_size(Jason.encode!(messages)) <= max_bytes do
      messages
    else
      [first | rest] = messages

      tail =
        rest
        |> Enum.reverse()
        |> Enum.reduce_while([], fn msg, acc ->
          candidate = [first, msg | acc]

          if byte_size(Jason.encode!(candidate)) <= max_bytes do
            {:cont, [msg | acc]}
          else
            {:halt, acc}
          end
        end)

      [first | tail]
    end
  end

  @doc false
  def run_research(queries, env, opts) do
    # Detach timed-out reads so an in-flight OAuth refresh can finish.
    read = fn ->
      ProactiveResearch.run_batch(queries, env, Keyword.put(opts, :timeout_ms, :infinity))
    end

    case run_bounded_gather(read, Keyword.fetch!(opts, :timeout_ms)) do
      {:ok, batch} ->
        batch

      {:error, reason} ->
        ProactiveResearch.failed_queries(queries, reason)
    end
  end

  @doc false
  def screening_plan(item, workspace, profile, timeout_ms) do
    screening_plan(item, timeout_ms, fn url ->
      run_bounded_gather(
        fn -> slack_reader(workspace, profile, item).(url) end,
        min(timeout_ms, @gather_timeout_ms)
      )
    end)
  end

  @doc false
  def screening_plan(item, timeout_ms, fetch) do
    queries = verification_queries(item)

    cond do
      queries == [] or item["toolkit"] != "slack" ->
        {queries, []}

      timeout_ms <= 1_000 ->
        {queries, [thread_error(item, :timeout)]}

      true ->
        case fetch_thread(item, fetch) do
          {:ok, [_ | _] = messages} ->
            {verification_queries(item, messages), merge_research([], messages, [], item)}

          {:partial, messages} ->
            {verification_queries(item, messages), partial_thread(item, messages)}

          {:ok, []} ->
            {queries, [thread_error(item, :unavailable)]}

          {:error, reason} ->
            {queries, [thread_error(item, reason)]}
        end
    end
  end

  defp partial_thread(item, messages) do
    matches = merge_research([], messages, [], item)
    [Map.merge(thread_error(item, :partial), List.first(matches, %{}))]
  end

  defp thread_error(item, reason) do
    status = if reason in [:timeout, :no_grant, :partial], do: reason, else: :unavailable

    %{
      "source" => "slack_thread",
      "query" => item["url"] || "",
      "matches" => [],
      "status" => Atom.to_string(status)
    }
  end

  @doc false
  def verification_queries(item, thread \\ []) do
    case file_queries(item, thread) do
      [] ->
        []

      files ->
        ProactiveResearch.normalize_queries(files ++ issue_queries(item, item, thread),
          allowed_sources: ProactiveTrust.allowed_research_sources(item)
        )
    end
  end

  @doc false
  def file_queries(item, thread \\ []) do
    for text <- reference_texts(item, item, thread),
        url <- Comma.ProactiveText.scan_https_urls(text),
        byte_size(url) <= 512,
        %URI{host: "github.com", path: path} when is_binary(path) <- [URI.parse(url)],
        [_, repo, ref, file] <-
          Regex.scan(~r|^/([\w.-]+/[\w.-]+)/blob/([\w.-]+)/([\w./-]+)$|, path),
        not String.contains?(file, "/") or Regex.match?(~r/^[a-f0-9]{40}$/i, ref),
        query = "#{repo}@#{ref}:#{file}",
        String.length(query) <= 200 do
      %{"source" => "github_file", "query" => query}
    end
  end

  defp issue_queries(item, evidence, thread, keys \\ []) do
    extract_github_refs(item, evidence, thread)
    |> Enum.map(&%{"source" => "github_issue", "query" => &1})
    |> missing_queries(keys)
    |> Enum.take(@max_github_issues)
  end

  defp missing_queries(queries, keys) do
    Enum.reject(queries, &(Tuple.to_list(ProactiveResearch.query_key(&1)) in keys))
  end

  defp attempted(item) do
    for [source, target, _] <- List.wrap(item["queryOutcomes"]), do: [source, target]
  end

  defp verified_plan?(item, evidence) do
    keys = attempted(item)
    plan = if keys == [], do: [], else: verification_queries(item)

    plan != [] and missing_queries(plan, keys) == [] and
      issue_queries(item, evidence, [], keys) == [] and
      (item["toolkit"] != "slack" or ["slack_thread", String.downcase(item["url"] || "")] in keys)
  end

  defp build_follow_up_queries(item, evidence, full_thread, profile) do
    existing =
      for %{"source" => source, "query" => query} = entry <- List.wrap(evidence["research"]),
          is_binary(source) and is_binary(query),
          do: Tuple.to_list(ProactiveResearch.query_key(entry))

    sources =
      if item["toolkit"] == "slack" and research_slack_source_matches?(profile, item),
        do: ~w(memory pool slack_search),
        else: ~w(memory pool)

    anchor = build_anchor_query(item)
    extra = for source <- sources, is_binary(anchor), do: %{"source" => source, "query" => anchor}

    keys = existing ++ attempted(item)

    (issue_queries(item, evidence, full_thread, keys) ++ missing_queries(extra, keys))
    |> Enum.take(@max_research_queries)
  end

  defp extract_github_refs(item, evidence, full_thread) do
    reference_texts(item, evidence, full_thread)
    |> Enum.flat_map(fn text ->
      Regex.scan(@github_issue_re, text)
      |> Enum.map(fn [_full, repo, num] -> "#{repo}##{num}" end)
    end)
    |> Enum.uniq_by(&String.downcase/1)
  end

  defp reference_texts(item, evidence, thread) do
    ([item["url"], item["excerpt"], get_in(item, ["context", "text"])] ++
       Enum.map(List.wrap(evidence["linked"]), & &1["url"]) ++ Enum.map(thread, & &1["text"]))
    |> Enum.filter(&is_binary/1)
  end

  defp build_anchor_query(item) do
    title = ProviderDisplay.humanize_text(item["title"], item["facts"] || %{}) || ""

    clean =
      title
      |> String.replace(~r/https?:\/\/\S+/u, " ")
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    if String.length(clean) >= 4 do
      String.slice(clean, 0, 80)
    else
      nil
    end
  end

  defp merge_research(existing, full_thread, fresh_research, item) do
    existing_list = List.wrap(existing)

    thread_entry =
      case full_thread do
        [_ | _] ->
          channel =
            case get_in(item, ["facts", "channelName"]) do
              name when is_binary(name) and name != "" -> "#" <> String.trim_leading(name, "#")
              _ -> "slack_thread"
            end

          matches = full_thread |> Enum.take(-10) |> thread_matches()

          [%{"source" => "slack_thread", "query" => item["url"] || channel, "matches" => matches}]

        _ ->
          []
      end

    ProactiveResearch.merge_findings(thread_entry ++ List.wrap(fresh_research), existing_list)
  end

  defp thread_matches(messages) do
    if Enum.all?(messages, &(&1["speaker"] == "unknown")) do
      excerpt =
        messages
        |> Enum.map(fn msg -> "#{msg["author"]}: #{msg["text"]}" end)
        |> compress_thread(1_800)
        |> Enum.join("\n")

      [%{"title" => "Thread excerpt", "speaker" => "unknown", "snippet" => excerpt}]
    else
      messages
      |> Enum.map(fn msg ->
        %{"title" => msg["author"], "speaker" => msg["speaker"], "snippet" => msg["text"]}
      end)
      |> compress_thread(1_800)
    end
  end

  defp resolved_continues(item, opts) do
    case Keyword.fetch(opts, :continues) do
      {:ok, %{} = continues} -> continues
      {:ok, _} -> nil
      :error -> if(is_map(item["continues"]), do: item["continues"], else: nil)
    end
  end

  defp build_brief_input(
         item,
         screening_message,
         evidence,
         full_thread,
         reply_ok?,
         continues,
         prior_target
       ) do
    facts = item["facts"] || %{}

    prior_reminder =
      case prior_target do
        %{summary: %{} = summary} when map_size(summary) > 0 -> summary
        _ -> nil
      end

    %{
      "matter" =>
        %{
          "toolkit" => item["toolkit"],
          "app" => item["app"],
          "url" => item["url"],
          "title" => ProviderDisplay.humanize_text(item["title"], facts),
          "excerpt" => ProviderDisplay.humanize_text(item["excerpt"], facts),
          "relationship" => item["relationship"],
          "decision" => item["decision"],
          "role" => item["role"] || get_in(item, ["assessment", "role"]),
          "due" => get_in(item, ["assessment", "due"]),
          "cost" => get_in(item, ["assessment", "cost"]),
          "reason" => item["reason"],
          "continues" => continues,
          "priorReminder" => prior_reminder,
          "screeningMessage" => screening_message,
          "channel" => facts["channelName"],
          "sender" => facts["sender"] || facts["from"] || facts["author"]
        }
        |> Map.reject(fn {_k, v} -> v in [nil, ""] end),
      "fullThread" => full_thread,
      "linked" => CommaWeb.ProactiveEvidence.display(evidence["linked"]),
      "research" => List.wrap(evidence["research"]),
      "relatedContext" => List.wrap(item["relatedContext"]),
      "replyEligible" => reply_ok?
    }
  end

  defp finalize_message(raw_msg, item, evidence, merged_research, thread_urls, opts) do
    facts = item["facts"] || %{}
    matter = Map.put_new(item, "linked", List.wrap(evidence["linked"]))

    notebook =
      case Keyword.get(opts, :owner_ctx) do
        %{notebook: nb} -> nb
        _ -> nil
      end

    extra_research =
      case thread_urls do
        [_ | _] ->
          merged_research ++
            [%{"matches" => Enum.map(thread_urls, &%{"url" => &1})}]

        _ ->
          merged_research
      end

    verified_opts = [
      research: extra_research,
      related_context: List.wrap(item["relatedContext"]),
      notebook: notebook
    ]

    cleaned =
      raw_msg
      |> String.replace(@comma_marker_re, "")
      |> String.replace(@control_re, "")
      |> ProviderDisplay.humanize_text(facts)
      |> String.replace(@slack_markup_re, "")
      |> ProactiveCheck.sanitize_message_links(matter, [], verified_opts)
      |> String.replace(~r/[ \t]{2,}/, " ")
      |> String.trim()

    text_without_urls = Regex.replace(@any_url_re, cleaned, "")

    cond do
      cleaned == "" ->
        :error

      String.length(cleaned) > @max_message_chars ->
        :error

      not all_urls_verified?(cleaned, matter, verified_opts) ->
        :error

      Regex.match?(@raw_provider_id_re, text_without_urls) ->
        :error

      true ->
        {:ok, cleaned, verified_opts, matter}
    end
  end

  defp parse_brief_answer(answer, fresh_evidence?) when is_map(answer) do
    case Map.fetch(answer, "withdraw") do
      {:ok, true} ->
        parse_withdraw_answer(answer, fresh_evidence?)

      {:ok, false} ->
        parse_non_withdraw_answer(answer)

      :error ->
        parse_non_withdraw_answer(answer)

      {:ok, _invalid} ->
        :error
    end
  end

  defp parse_brief_answer(_answer, _fresh_evidence?), do: :error

  defp parse_withdraw_answer(answer, true) do
    msg_blank? =
      case Map.fetch(answer, "message") do
        {:ok, msg} when is_binary(msg) -> String.trim(msg) == ""
        _ -> false
      end

    draft_nil? = Map.fetch(answer, "replyDraft") == {:ok, nil}

    closes_prior_result =
      case Map.fetch(answer, "closesPrior") do
        :error -> {:ok, false}
        {:ok, val} when is_boolean(val) -> {:ok, val}
        {:ok, _invalid} -> :error
      end

    with true <- msg_blank?,
         true <- draft_nil?,
         {:ok, closes_prior?} <- closes_prior_result,
         reason when is_binary(reason) <- withdraw_reason(answer) do
      {:withdraw, reason, closes_prior?}
    else
      _ -> :error
    end
  end

  defp parse_withdraw_answer(_answer, _fresh_evidence?), do: :error

  defp parse_non_withdraw_answer(answer) do
    closes_prior_ok? =
      case Map.fetch(answer, "closesPrior") do
        :error -> true
        {:ok, false} -> true
        {:ok, _invalid} -> false
      end

    withdraw_reason_ok? =
      case Map.fetch(answer, "withdrawReason") do
        :error -> true
        {:ok, nil} -> true
        {:ok, _invalid} -> false
      end

    reply_draft_result =
      case Map.fetch(answer, "replyDraft") do
        {:ok, nil} ->
          {:ok, nil}

        {:ok, %{"body" => body} = draft} when is_binary(body) ->
          trimmed = String.trim(body)

          if trimmed != "" and String.length(trimmed) <= 500,
            do: {:ok, draft},
            else: :error

        _ ->
          :error
      end

    with true <- closes_prior_ok?,
         true <- withdraw_reason_ok?,
         {:ok, msg} when is_binary(msg) <- Map.fetch(answer, "message"),
         {:ok, draft} <- reply_draft_result do
      {:notify, msg, draft}
    else
      _ -> :error
    end
  end

  defp withdraw_reason(%{"withdrawReason" => reason}) when is_binary(reason) do
    trimmed =
      reason
      |> String.replace(@comma_marker_re, "")
      |> String.replace(@control_re, "")
      |> String.trim()

    if trimmed != "" and String.length(trimmed) <= 300, do: trimmed, else: nil
  end

  defp withdraw_reason(_answer), do: nil

  defp all_urls_verified?(text, matter, verified_opts) when is_binary(text) do
    Regex.scan(@any_url_re, text)
    |> Enum.all?(fn [raw_url] ->
      clean_url = Comma.ProactiveText.strip_trailing_url_punct(raw_url)

      clean_url != "" and
        ProactiveCheck.sanitize_message_links(clean_url, matter, [], verified_opts) == clean_url
    end)
  end

  @doc """
  Validates and server-grounds an optional model-authored reply draft against
  the item's canonical Slack permalink or Gmail metadata. Returns `nil` unless
  the matter is reply-eligible and all target fields are server-verified.
  """
  @spec ground_reply_draft(map(), term(), keyword()) :: map() | nil
  def ground_reply_draft(item, draft, verified_opts \\ [])

  def ground_reply_draft(item, %{"body" => raw_body}, verified_opts)
      when is_map(item) and is_binary(raw_body) do
    max_chars =
      if item["toolkit"] == "slack", do: @max_slack_draft_chars, else: @max_gmail_draft_chars

    with true <- reply_eligible?(item),
         body when is_binary(body) <-
           sanitize_draft_body(raw_body, item, verified_opts, max_chars) do
      case item["toolkit"] do
        "slack" -> ground_slack_reply(item, body)
        "gmail" -> ground_gmail_reply(item, body)
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  def ground_reply_draft(_item, _draft, _verified_opts), do: nil

  defp attach_reply_draft(evidence, item, raw_draft, verified_opts) do
    case ground_reply_draft(item, raw_draft, verified_opts) do
      nil ->
        evidence

      %{"kind" => kind} = draft ->
        suggestion =
          case kind do
            "reply_slack" ->
              %{
                "kind" => "reply_slack",
                "tool" => "personal_im.send_message",
                "channel_id" => draft["channel_id"],
                "thread_ts" => draft["thread_ts"],
                "channel_name" => draft["channel_name"],
                "body" => draft["body"]
              }
              |> Map.reject(fn {_k, v} -> is_nil(v) or v == "" end)

            "draft_gmail" ->
              %{
                "kind" => "draft_gmail",
                "tool" => "composio.execute",
                "action" => "GMAIL_CREATE_EMAIL_DRAFT",
                "to" => draft["to"],
                "subject" => draft["subject"],
                "thread_id" => draft["thread_id"],
                "body" => draft["body"]
              }
              |> Map.reject(fn {_k, v} -> is_nil(v) or v == "" end)
          end

        execution =
          case evidence["execution"] do
            %{"suggested_actions" => actions} = existing when is_list(actions) ->
              if Enum.any?(actions, &(&1["kind"] == kind)) do
                existing
              else
                # Put the grounded reply draft first so personal-assistant
                # reminders recommend replying directly before secondary coding
                # actions while keeping the primary coding action in slot 2.
                {code_actions, other_actions} =
                  Enum.split_with(actions, &MapSet.member?(@grounded_code_kinds, &1["kind"]))

                merged = [suggestion] ++ code_actions ++ other_actions

                existing
                |> Map.put("actionable", true)
                |> Map.put("suggested_actions", merged)
              end

            %{} = existing ->
              Map.merge(existing, %{"actionable" => true, "suggested_actions" => [suggestion]})

            _ ->
              %{"actionable" => true, "suggested_actions" => [suggestion]}
          end

        evidence
        |> Map.put("reply_draft", draft)
        |> Map.put("execution", execution)
    end
  end

  defp ground_slack_reply(item, body) do
    with {:ok, %{channel: channel_id, thread_ts: thread_ts}} <- parse_slack_url(item["url"]) do
      channel_name =
        case get_in(item, ["facts", "channelName"]) do
          name when is_binary(name) ->
            trimmed = name |> String.trim() |> String.trim_leading("#")
            if trimmed != "" and not Regex.match?(~r/^[CDG][A-Z0-9]{7,}$/, trimmed), do: trimmed

          _ ->
            nil
        end

      %{
        "kind" => "reply_slack",
        "account_id" => item["sourceId"],
        "channel_id" => channel_id,
        "thread_ts" => thread_ts,
        "channel_name" => channel_name,
        "source_url" => item["url"],
        "body" => body
      }
      |> Map.reject(fn {_k, v} -> is_nil(v) or v == "" end)
    else
      _ -> nil
    end
  end

  defp ground_gmail_reply(item, body) do
    facts = item["facts"] || %{}
    record = item["record"]
    provider_ids = if is_struct(record), do: record.provider_ids || %{}, else: %{}
    subject = ProviderDisplay.humanize_text(item["title"], facts) |> to_string() |> String.trim()
    to_email = groundable_gmail_reply_mailbox(item)
    thread_id = provider_ids["threadId"] || facts["threadId"]
    message_id = provider_ids["messageId"] || facts["messageId"]

    if is_binary(item["url"]) and item["url"] != "" and subject != "" and is_binary(to_email) do
      %{
        "kind" => "draft_gmail",
        "account_id" => item["sourceId"],
        "to" => to_email,
        "subject" => reply_subject(subject),
        "thread_id" => thread_id,
        "message_id" => message_id,
        "source_url" => item["url"],
        "body" => body
      }
      |> Map.reject(fn {_k, v} -> is_nil(v) or v == "" end)
    else
      nil
    end
  end

  defp groundable_gmail_reply_mailbox(item) when is_map(item) do
    facts = if is_map(item["facts"]), do: item["facts"], else: %{}
    raw = facts["from"] || facts["sender"]

    with raw when is_binary(raw) <- raw,
         false <- Regex.match?(@via_group_relay_re, raw),
         email when is_binary(email) <- parse_single_mailbox(raw),
         [local | _] <- String.split(email, "@", parts: 2),
         [base_local | _] <- String.split(local, "+", parts: 2),
         false <- Regex.match?(@automated_gmail_local_re, base_local) do
      email
    else
      _ -> nil
    end
  end

  defp groundable_gmail_reply_mailbox(_), do: nil

  @doc false
  def parse_single_mailbox(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "" ->
        nil

      # `RecommendationMemberSelection` slices `facts["sender"]` to 160 chars
      # without an ellipsis; refuse any value at or above that ceiling so a
      # silently truncated domain (e.g. `.org.uk` -> `.org`) or multi-recipient
      # header can never be misread as a different mailbox.
      String.length(raw) >= @sender_display_slice_limit ->
        nil

      String.ends_with?(trimmed, "…") or String.ends_with?(trimmed, "...") ->
        nil

      String.contains?(trimmed, ["<", ">"]) ->
        case Regex.run(@angle_mailbox_re, trimmed) do
          [_, email] -> email
          _ -> nil
        end

      true ->
        case Regex.run(@bare_mailbox_re, trimmed) do
          [_, email] -> email
          _ -> nil
        end
    end
  end

  def parse_single_mailbox(_raw), do: nil

  defp reply_subject(subject) do
    if Regex.match?(~r/^re:/i, subject), do: subject, else: "Re: " <> subject
  end

  defp sanitize_draft_body(raw, item, verified_opts, max_chars) when is_binary(raw) do
    facts = item["facts"] || %{}

    cleaned =
      raw
      |> String.replace(@comma_marker_re, "")
      |> String.replace(@control_re, "")
      |> ProviderDisplay.humanize_text(facts)
      |> String.trim()

    url_verified =
      if cleaned == "",
        do: "",
        else: ProactiveCheck.sanitize_message_links(cleaned, item, [], verified_opts)

    text_without_urls = Regex.replace(@any_url_re, cleaned, "")

    cond do
      cleaned == "" -> nil
      url_verified != cleaned -> nil
      not all_urls_verified?(cleaned, item, verified_opts) -> nil
      Regex.match?(@raw_provider_id_re, text_without_urls) -> nil
      Regex.match?(@placeholder_re, cleaned) -> nil
      String.length(cleaned) > max_chars -> nil
      true -> cleaned
    end
  end

  defp parse_slack_url(url) when is_binary(url) do
    uri = URI.parse(url)
    path = uri.path || ""

    with "https" <- uri.scheme,
         host when is_binary(host) <- uri.host,
         true <- Regex.match?(@slack_host_re, host),
         [_, channel, digits] <- Regex.run(@slack_archive_path_re, path) do
      msg_ts =
        if byte_size(digits) > 6 do
          {secs, micros} = String.split_at(digits, -6)
          secs <> "." <> micros
        else
          nil
        end

      query_ts =
        case uri.query do
          q when is_binary(q) and q != "" ->
            try do
              case URI.decode_query(q)["thread_ts"] do
                ts when is_binary(ts) ->
                  if Regex.match?(@slack_thread_ts_re, ts), do: ts

                _ ->
                  nil
              end
            rescue
              ArgumentError -> nil
            end

          _ ->
            nil
        end

      thread_ts = query_ts || msg_ts

      if is_binary(thread_ts) do
        {:ok, %{channel: channel, thread_ts: thread_ts, message_ts: msg_ts}}
      else
        :error
      end
    else
      _ -> :error
    end
  end

  defp parse_slack_url(_url), do: :error

  defp research_slack_source_matches?(profile, item) do
    first_research_slack =
      Enum.find(profile.sources || [], fn source ->
        is_map(source) and source["enabled"] == true and source["kind"] == "managed_oauth" and
          source["appId"] == "slack" and is_binary(source["connectionId"]) and
          source["connectionId"] != ""
      end)

    matched = enabled_slack_source(profile, item)
    is_map(first_research_slack) and matched == first_research_slack
  end

  defp enabled_slack_source(profile, item) do
    enabled =
      Enum.filter(profile.sources || [], fn source ->
        source["kind"] == "managed_oauth" and
          source["appId"] == "slack" and
          source["enabled"] != false
      end)

    case item["sourceId"] do
      id when is_binary(id) and id != "" ->
        Enum.find(enabled, &(&1["connectionId"] == id))

      _ ->
        case enabled do
          [single] -> single
          _ -> nil
        end
    end
  end

  defp thread_speaker(%{"user" => user} = message, owner)
       when is_binary(user) and user != "" and is_binary(owner) and owner != "" do
    if user == owner and is_nil(message["bot_id"]), do: "owner", else: "other"
  end

  defp thread_speaker(_, _), do: "unknown"

  defp resolve_sender(%{"user" => uid} = msg, user_names) when is_binary(uid) do
    user_names[uid] || get_in(msg, ["user_profile", "display_name"]) ||
      get_in(msg, ["user_profile", "real_name"]) || msg["username"]
  end

  defp resolve_sender(%{"username" => name}, _user_names) when is_binary(name) and name != "",
    do: name

  defp resolve_sender(%{"bot_profile" => %{"name" => name}}, _user_names)
       when is_binary(name) and name != "",
       do: name

  defp resolve_sender(_msg, _user_names), do: nil

  defp media_placeholder(msg) when is_map(msg) do
    files = List.wrap(msg["files"])
    atts = List.wrap(msg["attachments"])

    cond do
      Enum.any?(files, &image_file?/1) or Enum.any?(atts, &image_att?/1) -> "[shared image]"
      files != [] or atts != [] -> "[shared attachment]"
      true -> ""
    end
  end

  defp image_file?(%{"mimetype" => m}) when is_binary(m),
    do: String.starts_with?(String.downcase(m), "image/")

  defp image_file?(_), do: false
  defp image_att?(%{"image_url" => u}) when is_binary(u) and u != "", do: true
  defp image_att?(%{"thumb_url" => u}) when is_binary(u) and u != "", do: true
  defp image_att?(_), do: false

  defp collect_thread_urls(full_thread) do
    full_thread
    |> Enum.flat_map(&Comma.ProactiveText.scan_https_urls(&1["text"] || ""))
    |> Enum.uniq()
  end

  defp ts_sort_key(ts) when is_binary(ts) do
    case Float.parse(ts) do
      {num, _} -> num
      :error -> 0.0
    end
  end

  defp ts_sort_key(_), do: 0.0

  defp resolve_locale(profile, opts) do
    cond do
      is_binary(opts[:locale]) and opts[:locale] != "" ->
        opts[:locale]

      is_list(opts[:history]) ->
        case CommaWeb.ProactiveOwnerContext.effective_locale(opts[:history], nil) do
          inferred when is_binary(inferred) and inferred != "" -> inferred
          _ -> fallback_locale(profile)
        end

      true ->
        fallback_locale(profile)
    end
  end

  defp fallback_locale(profile) do
    cond do
      is_binary(Map.get(profile, :locale)) and Map.get(profile, :locale) != "" ->
        Map.get(profile, :locale)

      is_binary(Map.get(profile, :user_id)) ->
        Comma.Accounts.locale(profile.user_id)

      true ->
        nil
    end
  end

  defp code_item?(item) when is_map(item),
    do: item["pool"] == "code" or get_in(item, ["assessment", "code"]) == true

  defp code_item?(_), do: false

  defp prep_item?(item) when is_map(item),
    do:
      item["pool"] == "prep" or item["meeting_prep"] == true or
        item["relationship"] == "upcoming_meeting_prep" or
        get_in(item, ["assessment", "prep"]) == true

  defp prep_item?(_), do: false

  defp clip_graphemes(text, max) when is_binary(text) do
    clean = String.trim(text)
    if String.length(clean) <= max, do: clean, else: String.slice(clean, 0, max - 1) <> "…"
  end
end
