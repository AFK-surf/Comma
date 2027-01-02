defmodule CommaWeb.ProactiveDreamer do
  @moduledoc """
  Stage 1 read-only open-world discovery worker (`Dreamer -> Parent`).
  Reads closed-section portrait anchors via `StandingMemoryAdapter`, runs bounded
  Exa queries, and records at most 1 candidate in `Comma.MemberSourceItems`
  under `source_id: "internal:open_web"`.
  """

  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 2,
    unique: [period: 86_400, fields: [:worker, :args], states: :incomplete]

  require Logger

  alias Comma.Data.RecommendationProfile
  alias Comma.{MemberSourceItems, ProactiveText, Repo}

  alias CommaWeb.{
    HomeMail,
    MemberPortrait,
    Proactive,
    ProactiveCheck,
    ProactiveEvidence,
    ProactiveModel,
    ProactiveOwner,
    ProactivePeriodicRetry,
    ProactiveResearch,
    ProactiveRoutine,
    RecommendationRenderer,
    StandingMemoryAdapter
  }

  alias SalixAgent.{Decide, ProactiveHandoffGuard}
  alias SalixAgent.Tools.Web

  @cooldown_ms 24 * 60 * 60 * 1_000
  @max_queries 3
  @max_results_per_query 5
  @max_read_urls 3
  @shallow_page_chars 8_000
  @deep_page_chars 32_000
  @jev_max_candidates 8
  @jev_min_score_milli 1_500
  @jev_top_k_urls 2
  @jev_max_total_pages 3
  @jev_criteria [
    "0: Homonym/different product, unrelated, generic portal, or low-value fluff/SEO listicle (skip)",
    "1: Weakly related or noisy; probably not worth reading",
    "2: Relevant secondary report, user discussion, or ecosystem/compliance update worth reading",
    "3: Directly about the anchor product or authoritative official/primary source with concrete facts (top priority)"
  ]
  @max_seen_fact_fps 64
  @run_budget_ms 85_000
  @min_followup_ms 20_000
  @selection_timeout_ms 30_000
  @max_horizon_days 30
  @max_why_now_bytes 240
  @max_location_bytes 80
  @discovery_source_id MemberSourceItems.discovery_source_id()

  @doc "Queues a daily Stage 1 discovery check; in-flight/scheduled jobs deduplicate."
  def enqueue(%RecommendationProfile{} = profile, opts \\ []) when is_list(opts) do
    bypass_billing? = Keyword.get(opts, :bypass_billing_cooldown, false) == true

    if not bypass_billing? and ProactiveCheck.billing_cooldown_active?(profile.id) do
      {:ok, :billing_cooldown}
    else
      %{"profile_id" => profile.id} |> new() |> then(&Oban.insert(Comma.Oban, &1))
    end
  end

  @impl Oban.Worker
  def timeout(_job), do: 90_000

  @impl Oban.Worker
  def backoff(job), do: ProactivePeriodicRetry.backoff(job)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"profile_id" => profile_id}} = job) do
    Logger.metadata(profile_id: profile_id)

    with %RecommendationProfile{} = profile <- Repo.get(RecommendationProfile, profile_id),
         {:ok, %{"status" => "active"} = user} <- Comma.Accounts.get_user(profile.user_id),
         {:ok, workspace} <-
           Comma.Workspaces.authorize_capability(
             user,
             %{},
             profile.workspace_id,
             :personal_recommendations
           ),
         true <- Comma.Workspaces.personal_owner?(workspace, profile.user_id),
         true <- ProactiveOwner.single_owner_workspace?(workspace, profile.user_id),
         {:ok, workspace, ctx, _home} <-
           HomeMail.context(user, %{}, workspace["default_group_id"]),
         {:ok, true} <- Proactive.automatic?(ctx.group_id, profile.user_id) do
      if ProactiveCheck.billing_cooldown_active?(profile.id) and
           not ProactiveCheck.billing_recovered?(workspace) do
        {:ok, :billing_cooldown}
      else
        case run(workspace, profile, decide_ctx: ctx) do
          {:ok, _result} ->
            :ok

          {:error, reason} ->
            Logger.warning("proactive_dreamer failed reason=#{inspect(reason, limit: 3)}")
            ProactivePeriodicRetry.disposition(reason, job)
        end
      end
    else
      _ -> :ok
    end
  end

  @doc "Executes one read-only Stage 1 discovery pass for `(workspace, profile)`."
  def run(workspace, %RecommendationProfile{} = profile, opts \\ [])
      when is_map(workspace) and is_list(opts) do
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)
    now_ms = DateTime.to_unix(now, :millisecond)
    state = MemberSourceItems.discovery_state(profile.id)
    prev_bound = (state && state.bound) || %{}
    last_ms = prev_bound["last_dream_at_ms"]

    cond do
      Keyword.get(opts, :bypass_cooldown, false) != true and
        is_integer(last_ms) and now_ms - last_ms < @cooldown_ms ->
        {:ok, :cooldown}

      not non_privacy_standard_owner?(workspace, profile.user_id) ->
        {:ok, :ineligible}

      not standing_memory_enabled_for?(workspace) ->
        {:ok, :standing_memory_disabled}

      true ->
        execute_discovery(workspace, profile, prev_bound, now, now_ms, opts)
    end
  end

  defp execute_discovery(workspace, profile, prev_bound, now, now_ms, opts) do
    expected_gen = profile.proactive_reset_generation
    group_id = workspace["default_group_id"]
    deadline_ms = SystemsClock.monotonic_time(:millisecond) + @run_budget_ms

    parsed =
      workspace |> StandingMemoryAdapter.closed_portrait_statements() |> MemberPortrait.entries()

    with [_ | _] = anchors <- StandingMemoryAdapter.discovery_anchors(workspace) do
      chosen = pick_anchor(anchors)
      location = MemberPortrait.closed_discovery_location(parsed)
      exclusions = MemberPortrait.closed_exclusion_subjects(parsed)
      timezone = profile.timezone || "Etc/UTC"
      local_date = local_date_for(now, timezone)
      locale = Comma.Accounts.locale(profile.user_id) || "en"
      seen_fps = List.wrap(prev_bound["seen_fact_fps"]) |> Enum.filter(&is_binary/1)
      base_bound = %{"last_dream_at_ms" => now_ms, "seen_fact_fps" => seen_fps}

      ctx = chosen[:context]

      safe_ctx =
        &(is_binary(&1) and &1 != "" and not excluded_text?(&1, exclusions) and
            not private_query?(&1))

      anchor = %{"kind" => chosen.kind, "terms" => chosen.terms}
      anchor = if safe_ctx.(ctx), do: Map.put(anchor, "context", ctx), else: anchor
      lp = for(%{kind: "loop", context: c} <- anchors, safe_ctx.(c), uniq: true, do: c)
      date = Date.to_iso8601(local_date)
      base = %{"anchor" => anchor, "location" => location, "localDate" => date}
      plan_in = Map.merge(base, %{"step" => "plan", "locale" => locale})
      plan_in = if is_nil(location), do: Map.delete(plan_in, "location"), else: plan_in
      plan_in = if lp == [], do: plan_in, else: Map.put(plan_in, "activeLoops", Enum.take(lp, 4))
      search_fn = Keyword.get(opts, :search_fn, &default_search/1)
      read_fn = Keyword.get(opts, :read_fn, &default_read/3)
      enqueue_fn = Keyword.get(opts, :enqueue_check_fn, &ProactiveCheck.enqueue/1)
      save = &record_checked(profile.id, group_id, profile.user_id, &1, &2, now, expected_gen, &3)

      with {:ok, plan} <- call_model(workspace, profile, plan_in, deadline_ms, opts[:plan_fn]),
           [_ | _] = queries <- sanitize_queries(plan, exclusions),
           {:ok, [_ | _] = results} <- run_search(queries, search_fn, exclusions, deadline_ms),
           d_ctx = decide_ctx(Keyword.fetch(opts, :decide_ctx), workspace),
           d_fn = opts[:decide_fn],
           {mode, [_ | _] = pick, rej} <- prescreen_candidates(results, anchor, d_ctx, d_fn),
           jev? = mode == :jev_ok,
           chars = if(jev?, do: @deep_page_chars, else: @shallow_page_chars),
           lim = if(jev?, do: @jev_top_k_urls, else: @max_read_urls),
           hop1_req = Enum.take(pick, lim),
           {:ok, [_ | _] = grounded} <- read_candidates(hop1_req, read_fn, chars, deadline_ms),
           safe_excl = Enum.reject(exclusions, &private_query?/1),
           sel_meta = %{"step" => "select", "timezone" => timezone, "exclusions" => safe_excl},
           sel_call = &call_model(workspace, profile, &1, deadline_ms, opts[:select_fn]),
           jev = {anchor, jev?, chars, rej, d_ctx, d_fn, hop1_req},
           sel_base = Map.merge(base, sel_meta),
           hop = %{base: sel_base, q: queries, r: results, ex: exclusions, jev: jev},
           {:ok, sel, grounded} <-
             select_with_followup(hop, grounded, search_fn, read_fn, deadline_ms, sel_call) do
        case validate_candidate(sel, grounded, chosen, location, local_date) do
          {:ok, item} ->
            fp = fact_fingerprint(item)
            txt = "#{item["title"]} #{item["excerpt"]} #{get_in(item, ["facts", "whyNow"])}"

            cond do
              excluded_text?(txt, exclusions) ->
                save.([], base_bound, :silent_filtered)

              fp in seen_fps ->
                save.([], base_bound, :silent_duplicate)

              true ->
                fps = Enum.take(Enum.uniq([fp | seen_fps]), @max_seen_fact_fps)
                bound = Map.put(base_bound, "seen_fact_fps", fps)

                case save.([item], bound, {:recorded, item}) do
                  {:ok, {:recorded, ^item}, %{new: n, changed: c}} ->
                    if n + c > 0, do: _ = enqueue_fn.(profile.id)
                    {:ok, {:recorded, item}}

                  {:ok, status} ->
                    {:ok, status}
                end
            end

          :none ->
            save.([], base_bound, :silent_filtered)
        end
      else
        empty when empty in [[], {:ok, []}] -> save.([], base_bound, :silent_no_results)
        {:jev_ok, [], _} -> save.([], base_bound, :silent_no_results)
        {:error, _} = error -> error
      end
    else
      [] -> {:ok, :no_interests}
    end
  end

  defp record_checked(profile_id, group_id, user_id, items, bound, now, expected_gen, tag) do
    if is_binary(group_id) and group_id != "" and is_binary(user_id) and user_id != "" and
         match?({:ok, true}, Proactive.automatic?(group_id, user_id)) do
      {:ok, counts} =
        MemberSourceItems.record_discovery(profile_id, items, bound, now,
          expected_reset_generation: expected_gen
        )

      cond do
        Map.get(counts, :stale_generation) == true -> {:ok, :stale_generation}
        match?({:recorded, _}, tag) -> {:ok, tag, counts}
        true -> {:ok, tag}
      end
    else
      {:ok, :automatic_disabled}
    end
  end

  defp standing_memory_enabled_for?(workspace) when is_map(workspace) do
    with true <- SystemsRuntime.get_env(:salix_agent, :standing_memory_enabled, true) == true,
         id when is_binary(id) and id != "" <- workspace["id"],
         %Comma.Data.Workspace{} = ws <- Repo.get(Comma.Data.Workspace, id),
         {:ok, {true, false}} <- Comma.StandingMemory.effective_toggle_checked(ws) do
      true
    else
      _ -> false
    end
  end

  defp non_privacy_standard_owner?(workspace, owner_id) do
    group_id = workspace["default_group_id"]

    with true <- Comma.Workspaces.personal_owner?(workspace, owner_id),
         true <- ProactiveOwner.single_owner_workspace?(workspace, owner_id),
         true <- is_binary(group_id) and group_id != "",
         {:ok, %{} = group} <- Salix.Control.Groups.get(group_id),
         true <- group["project_kind"] != "privacy" do
      true
    else
      _ -> false
    end
  end

  defp interest_terms_of(%{terms: terms}) when is_list(terms), do: terms

  defp interest_terms_of(%{"watch" => watch}) do
    for "term:" <> raw <- List.wrap(watch), t = String.trim(raw), t != "", do: t
  end

  defp interest_terms_of(_), do: []

  defp pick_anchor(anchors) do
    groups = Enum.group_by(anchors, & &1.kind) |> Map.values()
    bucket = Enum.at(groups, SystemsRuntime.Proc.uniform(length(groups)) - 1)
    Enum.at(bucket, SystemsRuntime.Proc.uniform(length(bucket)) - 1)
  end

  defp sanitize_queries(plan, excl, limit \\ @max_queries, skip \\ MapSet.new())

  defp sanitize_queries(%{"queries" => raw}, excl, limit, skip) when is_list(raw) do
    raw
    |> Enum.filter(&is_binary/1)
    |> Enum.reject(&(private_query?(&1) or excluded_url?(&1, excl)))
    |> Enum.map(&(&1 |> String.replace(~r/\s+/u, " ") |> String.trim() |> String.slice(0, 180)))
    |> Enum.reject(&(&1 == "" or excluded_url?(&1, excl) or String.downcase(&1) in skip))
    |> Enum.uniq_by(&String.downcase/1)
    |> Enum.take(limit)
  end

  defp sanitize_queries(_, _, _, _), do: []

  defp private_query?(q), do: Enum.any?([q, safe_decode(q)], &private_raw?/1)

  defp private_raw?(q),
    do:
      StandingMemoryAdapter.contains_private_path_or_email?(q) or
        Regex.match?(~r/repo:\S+/iu, q) or sensitive_text?(q)

  defp sensitive_text?(s),
    do:
      Regex.match?(~r/\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b/iu, s) or
        SalixStore.CredentialRedaction.contains_credential?(s) or
        SalixStore.StatementList.contains_credential?(s)

  defp run_search(queries, search_fn, exclusions, dl) do
    q_list = Enum.map(queries, &%{"source" => "web_search", "query" => &1})
    opts = [allowed_sources: ~w(web_search), timeout_ms: rem_ms(dl, 12_000), deadline_ms: dl]
    batch = ProactiveResearch.run_batch(q_list, %{web_search: &search_rows(search_fn, &1)}, opts)

    if Enum.any?(Map.values(batch.query_outcomes), &(&1 == :ok)) do
      buckets =
        for f <- batch.findings do
          for r <- List.wrap(f["matches"]),
              url when is_binary(url) <- [public_url(r["url"])],
              title = String.trim(to_string(r["title"] || "")),
              excerpt = String.trim(to_string(r["text"] || r["excerpt"] || "")),
              title != "" and not excluded_url?(url, exclusions) and
                not excluded_text?(title <> " " <> excerpt, exclusions),
              do: %{"url" => url, "title" => title, "excerpt" => excerpt}
        end

      {:ok, buckets |> round_robin() |> Enum.uniq_by(& &1["url"])}
    else
      {:error, :search_unavailable}
    end
  end

  defp round_robin(buckets) do
    case Enum.reject(buckets, &(&1 == [])) do
      [] -> []
      non_empty -> Enum.map(non_empty, &hd/1) ++ round_robin(Enum.map(non_empty, &tl/1))
    end
  end

  defp search_rows(search_fn, q) do
    with {:ok, rows} when is_list(rows) <- search_fn.(q) do
      for r <- rows,
          t = String.slice(to_string(r["text"] || r["excerpt"] || r[:text] || ""), 0, 400),
          do: %{
            "url" => r["url"] || r[:url] || "",
            "title" => r["title"] || r[:title] || "",
            "text" => t
          }
    else
      _ -> {:error, :unavailable}
    end
  end

  defp decide_ctx({:ok, %{} = ctx}, _), do: {:ok, ctx}
  defp decide_ctx({:ok, _}, _), do: :error
  defp decide_ctx(:error, ws), do: ProactiveRoutine.jev_decide_context(ws)

  @doc false
  def prescreen_candidates([], _, _, _), do: {:none, [], MapSet.new()}

  def prescreen_candidates(cands, anchor, d_ctx, d_fn) do
    with {:ok, ctx} <- d_ctx,
         {:ok, idx, args} <- jev_args(Enum.take(cands, @jev_max_candidates), anchor),
         {:ok, %{"answers" => ans}} when is_map(ans) <- call_decide(args, ctx, d_fn),
         scores = for({c, i} <- idx, s = jev_score(ans["c#{i}"]), is_integer(s), do: {s, i, c}),
         true <- length(scores) == length(idx) do
      {kept, low} = Enum.split_with(scores, &(elem(&1, 0) >= @jev_min_score_milli))
      sorted = kept |> Enum.sort_by(&{-elem(&1, 0), elem(&1, 1)}) |> Enum.map(&elem(&1, 2))
      {:jev_ok, sorted, MapSet.new(low, &elem(&1, 2)["url"])}
    else
      _ -> {:fallback, cands, MapSet.new()}
    end
  rescue
    _ -> {:fallback, cands, MapSet.new()}
  end

  defp jev_score(%{"score_milli" => s}) when is_integer(s) and s in 0..3_000, do: s
  defp jev_score(_), do: nil
  defp jev_args([], _), do: :error

  defp jev_args(batch, anchor) do
    idx = Enum.with_index(batch)
    s = &ProactiveText.slice_utf8(&1 || "", &2)

    qs =
      Map.new(idx, fn {c, i} ->
        ins =
          "Rate whether this page (#{s.(c["url"], 320)} | #{s.(c["title"], 160)} | #{s.(c["excerpt"], 360)}) " <>
            "is genuinely relevant to the user anchor (same product/company OR directly impacts their " <>
            "platform/ecosystem/users, NOT a homonym/different company, generic portal, or fluff/SEO listicle) " <>
            "and worth deep-reading."

        {"c#{i}", %{"type" => "score", "instructions" => ins, "criteria" => @jev_criteria}}
      end)

    args = %{"state" => %{"anchor" => anchor}, "questions" => qs}

    if Decide.validate(args) == :ok,
      do: {:ok, idx, args},
      else: jev_args(Enum.drop(batch, -1), anchor)
  end

  defp call_decide(a, ctx, f) when is_function(f, 2), do: f.(a, ctx)
  defp call_decide(a, _, f) when is_function(f, 1), do: f.(a)

  defp call_decide(a, ctx, _),
    do: Decide.system_call(a, ctx, entrypoint: "proactive_dreamer", settlement: "record")

  defp read_candidates([], _, _, _), do: {:ok, []}

  defp read_candidates(cands, read_fn, page_chars, dl) do
    urls = Enum.map(cands, & &1["url"])
    ms = rem_ms(dl, 15_000)
    res = if is_function(read_fn, 3), do: read_fn.(urls, ms, page_chars), else: read_fn.(urls, ms)

    with {:ok, pages} when is_list(pages) <- res do
      by_url =
        for %{"url" => raw} = p <- pages,
            text = String.trim(to_string(p["text"] || "")),
            text != "",
            url = ProactiveHandoffGuard.normalize_open_web_url(raw) || String.trim(raw),
            into: %{},
            do: {url, String.slice(text, 0, page_chars)}

      {:ok,
       for(c <- cands, txt = by_url[c["url"]], is_binary(txt), do: Map.put(c, "pageText", txt))}
    end
  end

  defp default_read(urls, ms, page_chars) do
    dl = SystemsClock.monotonic_time(:millisecond) + ms
    opts = [max_urls: @max_read_urls, max_characters: page_chars, deadline_ms: dl]
    Web.contents(urls, opts ++ [receive_timeout: min(ms, 8_000), retry: false])
  end

  defp select_with_followup(hop, g, search_fn, read_fn, dl, sel_call) do
    {anchor, jev?, chars, rej, d_ctx, d_fn, hop1_req} = hop.jev
    rem = if jev?, do: max(@jev_max_total_pages - length(hop1_req), 0), else: @max_read_urls

    sel_in =
      Map.merge(hop.base, %{"candidates" => g, "canFollowUp" => rem > 0 and fu_budget?(dl)})

    skip = MapSet.new(g ++ hop1_req, & &1["url"]) |> MapSet.union(rej)

    with {:ok, sel} <- sel_call.(sel_in) do
      with true <- rem > 0, {fu_q, fu_urls} <- followup_plan(sel, hop, skip, dl) do
        raw = if(fu_q != [], do: ok_list(run_search(fu_q, search_fn, hop.ex, dl)), else: [])
        raw = Enum.reject(raw, &(&1["url"] in skip))
        {mode, extra, e_rej} = prescreen_candidates(raw, anchor, d_ctx, d_fn)
        by_url = Map.new(hop.r ++ raw, &{&1["url"], &1})
        direct = for u <- fu_urls, u not in e_rej, do: by_url[u] || %{"url" => u, "title" => ""}
        to_read = (direct ++ extra) |> Enum.uniq_by(& &1["url"]) |> Enum.take(rem)
        r_chars = if(mode == :fallback and extra != [], do: @shallow_page_chars, else: chars)
        more = ok_list(read_candidates(to_read, read_fn, r_chars, dl))

        if more == [] or dl - SystemsClock.monotonic_time(:millisecond) <= 0 do
          {:ok, sel, g}
        else
          cap = if(jev?, do: @jev_max_total_pages, else: 2 * @max_read_urls)
          merged = Enum.take(g ++ more, cap)
          final_in = Map.merge(hop.base, %{"candidates" => merged, "canFollowUp" => false})
          with {:ok, final} <- sel_call.(final_in), do: {:ok, final, merged}
        end
      else
        _ -> {:ok, sel, g}
      end
    end
  end

  defp followup_plan(sel, hop, seen, dl) do
    fu = is_map(sel) && is_nil(sel["candidate"]) && (sel["follow_up"] || sel["followUp"])

    if is_map(fu) and fu_budget?(dl) do
      qs = sanitize_queries(fu, hop.ex, 2, MapSet.new(hop.q, &String.downcase/1))
      us = Enum.uniq(for r <- List.wrap(fu["urls"]), u = public_url(r), u != nil, do: u)
      us = Enum.reject(us, &(&1 in seen or excluded_url?(&1, hop.ex))) |> Enum.take(2)
      if qs != [] or us != [], do: {qs, us}, else: :none
    else
      :none
    end
  end

  defp public_url(raw) when is_binary(raw) do
    with {:ok, u} <- ProactiveEvidence.sanitize_public_fetch_url(raw),
         norm = ProactiveHandoffGuard.normalize_open_web_url(u) || u,
         false <- Enum.any?([raw, safe_decode(raw), safe_decode(norm)], &sensitive_text?/1),
         do: norm,
         else: (_ -> nil)
  end

  defp public_url(_), do: nil

  defp safe_decode(s), do: StandingMemoryAdapter.decode_percent(s)

  defp excluded_url?(u, ex), do: excluded_text?(u, ex) or excluded_text?(safe_decode(u), ex)
  defp ok_list({:ok, list}) when is_list(list), do: list
  defp ok_list(_), do: []
  defp fu_budget?(dl), do: dl - SystemsClock.monotonic_time(:millisecond) >= @min_followup_ms
  defp rem_ms(dl, cap), do: max(min(dl - SystemsClock.monotonic_time(:millisecond), cap), 1_000)

  defp fact_fingerprint(%{"url" => u, "facts" => f}),
    do: url_sha256(Jason.encode!([u, f["momentKey"], f["eventDate"], f["eventEndDate"]]))

  defp excluded_text?(text, exclusions) do
    down = String.downcase(text)
    Enum.any?(exclusions, &(&1 != "" and ProactiveText.term_in_text?(&1, down, down)))
  end

  defp default_search(query),
    do:
      Web.search(query,
        provider: :exa,
        limit: @max_results_per_query,
        receive_timeout: 8_000,
        retry: false
      )

  defp call_model(_workspace, _profile, input, _deadline_ms, fun) when is_function(fun, 1),
    do: fun.(input)

  defp call_model(workspace, profile, input, deadline_ms, _fun) do
    ProactiveModel.run_with_fallback(
      workspace,
      rem_ms(deadline_ms, @selection_timeout_ms),
      fn model, rem ->
        RecommendationRenderer.open_web_discovery(workspace, model, profile.user_id, input, rem)
      end,
      caller: "proactive_dreamer"
    )
  end

  @doc false
  def validate_candidate(selection, results, interest_entry, location, local_date \\ nil)

  def validate_candidate(
        %{"candidate" => %{} = pick},
        results,
        interest_entry,
        location,
        local_date
      ) do
    raw_url = String.trim(pick["url"] || "")
    url = ProactiveHandoffGuard.normalize_open_web_url(raw_url) || raw_url

    matched_result =
      Enum.find(results, fn r ->
        r_url = r["url"] || ""
        r_url == raw_url or ProactiveHandoffGuard.normalize_open_web_url(r_url) == url
      end)

    terms = interest_terms_of(interest_entry)
    raw_term = String.trim(pick["interest_term"] || pick["interestTerm"] || "")

    interest_term =
      cond do
        terms == [] -> nil
        raw_term == "" -> hd(terms)
        true -> Enum.find(terms, &(String.downcase(&1) == String.downcase(raw_term)))
      end

    title = String.trim(pick["title"] || (matched_result && matched_result["title"]) || "")
    why_now = String.trim(pick["why_now"] || pick["whyNow"] || "")
    raw_start = fetch_key(pick, "event_date", "eventDate")
    raw_end = fetch_key(pick, "event_end_date", "eventEndDate")

    with true <-
           is_map(matched_result) and is_binary(interest_term) and title != "" and why_now != "",
         {:ok, event_date_str, raw_end_str} <-
           parse_discovery_dates(raw_start, raw_end, local_date) do
      clipped_loc =
        if is_binary(location) and String.trim(location) != "",
          do: ProactiveText.slice_utf8(String.trim(location), @max_location_bytes)

      g_urls = MapSet.new(results, & &1["url"])

      supporting =
        for raw <- List.wrap(pick["supporting_urls"] || pick["supportingUrls"]),
            norm when is_binary(norm) <- [public_url(raw)],
            norm != url and MapSet.member?(g_urls, norm),
            uniq: true,
            do: norm

      ex =
        ProactiveText.blank_to_nil(matched_result["excerpt"]) || matched_result["pageText"] || ""

      {:ok,
       %{
         "source_id" => @discovery_source_id,
         "toolkit" => "open_web",
         "app" => "Open Web",
         "url" => url,
         "title" => String.slice(title, 0, 200),
         "excerpt" => String.slice(ex, 0, 600),
         "relationship" => "open_web_discovery",
         "facts" =>
           %{
             "eventDate" => event_date_str,
             "eventEndDate" => raw_end_str,
             "momentKey" => ascii_moment_key(pick["moment_key"] || pick["momentKey"], url),
             "interestTerm" => interest_term,
             "whyNow" => ProactiveText.slice_utf8(why_now, @max_why_now_bytes),
             "location" => clipped_loc,
             "supportingUrls" => if(supporting == [], do: nil, else: Enum.take(supporting, 2))
           }
           |> Map.reject(fn {_k, v} -> v in [nil, ""] end)
       }}
    else
      _ -> :none
    end
  end

  def validate_candidate(_selection, _results, _interest_entry, _location, _local_date), do: :none

  defp fetch_key(m, k1, k2), do: if(Map.has_key?(m, k1), do: m[k1], else: m[k2])

  @doc false
  def parse_discovery_dates(nil, nil, _), do: {:ok, nil, nil}

  def parse_discovery_dates(s, e, today) when is_binary(s) do
    s_str = String.trim(s)

    with {:ok, sd} <- Date.from_iso8601(s_str),
         {:ok, e_str, ed} <- parse_end_date(e, sd),
         true <- Date.compare(ed, sd) != :lt,
         true <- not match?(%Date{}, today) or in_horizon?(sd, ed, today) do
      {:ok, s_str, e_str}
    else
      _ -> :error
    end
  end

  def parse_discovery_dates(_, _, _), do: :error

  defp parse_end_date(nil, sd), do: {:ok, nil, sd}

  defp parse_end_date(e, _) when is_binary(e),
    do: with({:ok, ed} <- Date.from_iso8601(String.trim(e)), do: {:ok, String.trim(e), ed})

  defp parse_end_date(_, _), do: :error

  defp in_horizon?(sd, ed, d),
    do: Date.compare(d, ed) != :gt and Date.diff(sd, d) <= @max_horizon_days

  @doc "Produces a guaranteed non-empty ASCII moment key (never collapses CJK-only titles)."
  def ascii_moment_key(raw, url) do
    slug =
      if is_binary(raw),
        do:
          raw
          |> String.trim()
          |> String.downcase()
          |> String.replace(~r/[^a-z0-9]+/u, "_")
          |> String.trim("_")
          |> String.slice(0, 32),
        else: ""

    suffix = url_sha256(url) |> binary_part(0, 10)
    if slug == "", do: "web_" <> suffix, else: slug <> "_" <> suffix
  end

  defp url_sha256(url) when is_binary(url),
    do: :crypto.hash(:sha256, String.trim(url)) |> Base.encode16(case: :lower)

  defp local_date_for(%DateTime{} = now, timezone) do
    case DateTime.shift_zone(now, timezone || "Etc/UTC") do
      {:ok, local} -> DateTime.to_date(local)
      _ -> DateTime.to_date(now)
    end
  end
end
