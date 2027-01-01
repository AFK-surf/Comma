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
    ProactiveModel,
    ProactiveOwner,
    ProactivePeriodicRetry,
    RecommendationRenderer,
    StandingMemoryAdapter
  }

  alias SalixAgent.ProactiveHandoffGuard
  alias SalixAgent.Tools.Web

  @cooldown_ms 24 * 60 * 60 * 1_000
  @max_queries 3
  @max_results_per_query 5
  @max_seen_url_hashes 64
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
        case run(workspace, profile) do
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

    parsed =
      workspace |> StandingMemoryAdapter.closed_portrait_statements() |> MemberPortrait.entries()

    interests = MemberPortrait.closed_discovery_interests(parsed)

    exclusions =
      for %{"kind" => "exclusion"} = e <- parsed,
          raw <- List.wrap(e["watch"]) ++ [e["text"]],
          is_binary(raw),
          t =
            raw
            |> String.trim()
            |> String.trim_leading("term:")
            |> String.trim()
            |> String.downcase(),
          t != "",
          uniq: true,
          do: t

    with [_ | _] <- interests,
         cursor =
           if(is_integer(prev_bound["interest_cursor"]) and prev_bound["interest_cursor"] >= 0,
             do: prev_bound["interest_cursor"],
             else: 0
           ),
         chosen = Enum.at(interests, rem(cursor, length(interests))),
         location = MemberPortrait.closed_discovery_location(parsed),
         timezone = profile.timezone || "Etc/UTC",
         local_date = local_date_for(now, timezone),
         locale = Comma.Accounts.locale(profile.user_id) || "en",
         seen_hashes = List.wrap(prev_bound["seen_url_hashes"]) |> Enum.filter(&is_binary/1),
         queries = build_queries(chosen, location, local_date, locale),
         search_fn = Keyword.get(opts, :search_fn, &default_search/1),
         {:ok, results} <-
           collect_candidates(queries, search_fn, MapSet.new(seen_hashes), exclusions) do
      base_bound = %{
        "last_dream_at_ms" => now_ms,
        "interest_cursor" => cursor + 1,
        "seen_url_hashes" => seen_hashes
      }

      if results == [] do
        record_checked(
          profile.id,
          group_id,
          profile.user_id,
          [],
          base_bound,
          now,
          expected_gen,
          :silent_no_results
        )
      else
        input = %{
          "interest" => %{"text" => chosen.text, "terms" => chosen.terms},
          "location" => location,
          "localDate" => Date.to_iso8601(local_date),
          "timezone" => timezone,
          "exclusions" => exclusions,
          "candidates" => results
        }

        with {:ok, selection} <- select_candidate(workspace, profile, input, opts) do
          case validate_candidate(selection, results, chosen, location, local_date) do
            {:ok, item} ->
              next_seen =
                ([url_sha256(item["url"])] ++ seen_hashes)
                |> Enum.uniq()
                |> Enum.take(@max_seen_url_hashes)

              next_bound = Map.put(base_bound, "seen_url_hashes", next_seen)

              case record_checked(
                     profile.id,
                     group_id,
                     profile.user_id,
                     [item],
                     next_bound,
                     now,
                     expected_gen,
                     {:recorded, item}
                   ) do
                {:ok, {:recorded, ^item}, counts} ->
                  if counts.new > 0,
                    do:
                      _ =
                        Keyword.get(opts, :enqueue_check_fn, &ProactiveCheck.enqueue/1).(
                          profile.id
                        )

                  {:ok, {:recorded, item}}

                {:ok, status} ->
                  {:ok, status}
              end

            :none ->
              record_checked(
                profile.id,
                group_id,
                profile.user_id,
                [],
                base_bound,
                now,
                expected_gen,
                :silent_filtered
              )
          end
        end
      end
    else
      [] -> {:ok, :no_interests}
      {:error, _} = error -> error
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

  @doc false
  def build_queries(interest_entry, location, %Date{} = local_date, locale) do
    primary_term = hd(interest_terms_of(interest_entry))
    year = Integer.to_string(local_date.year)
    month = "#{year}-#{String.pad_leading(Integer.to_string(local_date.month), 2, "0")}"
    zh? = is_binary(locale) and String.starts_with?(String.downcase(locale), "zh")

    loc =
      if is_binary(location) do
        location
        |> String.replace(~r/^(?:常驻|居住在|居住于|住在|位于|lives in|based in|located in)\s*/iu, "")
        |> String.trim()
      end

    base =
      cond do
        is_binary(loc) and loc != "" and zh? ->
          ["#{primary_term} #{loc} 活动 日程 #{year}", "#{primary_term} #{loc} 预约 开放 #{month}"]

        is_binary(loc) and loc != "" ->
          [
            "#{primary_term} #{loc} events schedule #{year}",
            "#{primary_term} #{loc} registration tickets #{month}"
          ]

        zh? ->
          ["#{primary_term} 近期 活动 发售 日程 #{year}"]

        true ->
          ["#{primary_term} upcoming events release schedule #{year}"]
      end

    base
    |> Enum.map(&String.slice(String.trim(&1), 0, 180))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.take(@max_queries)
  end

  defp collect_candidates(queries, search_fn, seen_set, exclusions) do
    {items_rev, _seen, ok_count} =
      Enum.reduce(queries, {[], MapSet.new(), 0}, fn query, {acc, seen_batch, ok_n} ->
        case search_fn.(query) do
          {:ok, rows} when is_list(rows) ->
            {next_acc, next_seen} =
              rows
              |> Enum.take(@max_results_per_query)
              |> Enum.reduce({acc, seen_batch}, fn row, {r_acc, h_acc} ->
                raw_url = String.trim(row["url"] || row[:url] || "")
                url = ProactiveHandoffGuard.normalize_open_web_url(raw_url) || raw_url
                title = String.trim(row["title"] || row[:title] || "")
                excerpt = String.trim(row["text"] || row["excerpt"] || row[:text] || "")
                url_hash = url_sha256(url)

                skip? =
                  url == "" or title == "" or not Web.public_url?(url) or
                    MapSet.member?(seen_set, url_hash) or MapSet.member?(h_acc, url_hash) or
                    excluded_text?(title <> " " <> excerpt, exclusions)

                if skip? do
                  {r_acc, h_acc}
                else
                  cand = %{
                    "url" => url,
                    "title" => String.slice(title, 0, 200),
                    "excerpt" => String.slice(excerpt, 0, 600),
                    "publishedDate" => row["publishedDate"] || row["published_date"]
                  }

                  {[cand | r_acc], MapSet.put(h_acc, url_hash)}
                end
              end)

            {next_acc, next_seen, ok_n + 1}

          _ ->
            {acc, seen_batch, ok_n}
        end
      end)

    if ok_count == 0, do: {:error, :search_unavailable}, else: {:ok, Enum.reverse(items_rev)}
  end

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

  defp select_candidate(workspace, profile, input, opts) do
    case Keyword.get(opts, :select_fn) do
      fun when is_function(fun, 1) ->
        fun.(input)

      _ ->
        ProactiveModel.run_with_fallback(
          workspace,
          @selection_timeout_ms,
          fn model, remaining_ms ->
            RecommendationRenderer.open_web_discovery(
              workspace,
              model,
              profile.user_id,
              input,
              remaining_ms
            )
          end,
          caller: "proactive_dreamer"
        )
    end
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

    event_date_str = normalize_iso_date(pick["event_date"] || pick["eventDate"])
    raw_end_str = normalize_iso_date(pick["event_end_date"] || pick["eventEndDate"])
    title = String.trim(pick["title"] || (matched_result && matched_result["title"]) || "")
    why_now = String.trim(pick["why_now"] || pick["whyNow"] || "")

    if is_map(matched_result) and is_binary(interest_term) and title != "" and why_now != "" and
         valid_discovery_dates?(event_date_str, raw_end_str, local_date) do
      clipped_loc =
        if is_binary(location) and String.trim(location) != "",
          do: ProactiveText.slice_utf8(String.trim(location), @max_location_bytes)

      {:ok,
       %{
         "source_id" => @discovery_source_id,
         "toolkit" => "open_web",
         "app" => "Open Web",
         "url" => url,
         "title" => String.slice(title, 0, 200),
         "excerpt" => String.slice(matched_result["excerpt"] || "", 0, 600),
         "relationship" => "open_web_discovery",
         "facts" =>
           %{
             "eventDate" => event_date_str,
             "eventEndDate" => raw_end_str,
             "momentKey" => ascii_moment_key(pick["moment_key"] || pick["momentKey"], url),
             "interestTerm" => interest_term,
             "whyNow" => ProactiveText.slice_utf8(why_now, @max_why_now_bytes),
             "location" => clipped_loc
           }
           |> Map.reject(fn {_k, v} -> v in [nil, ""] end)
       }}
    else
      :none
    end
  end

  def validate_candidate(_selection, _results, _interest_entry, _location, _local_date), do: :none

  defp valid_discovery_dates?(start_str, end_str, local_date) when is_binary(start_str) do
    with {:ok, start_d} <- Date.from_iso8601(start_str),
         {:ok, end_d} <- parse_optional_end(end_str, start_d),
         true <- Date.compare(end_d, start_d) != :lt do
      case local_date do
        %Date{} = today ->
          Date.compare(today, end_d) != :gt and Date.diff(start_d, today) <= @max_horizon_days

        _ ->
          true
      end
    else
      _ -> false
    end
  end

  defp valid_discovery_dates?(_, _, _), do: false

  defp parse_optional_end(nil, start_d), do: {:ok, start_d}
  defp parse_optional_end(str, _start_d) when is_binary(str), do: Date.from_iso8601(str)
  defp parse_optional_end(_, _), do: :error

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

  defp normalize_iso_date(str) when is_binary(str),
    do: if(match?({:ok, _}, Date.from_iso8601(String.trim(str))), do: String.trim(str))

  defp normalize_iso_date(_), do: nil

  defp local_date_for(%DateTime{} = now, timezone) do
    case DateTime.shift_zone(now, timezone || "Etc/UTC") do
      {:ok, local} -> DateTime.to_date(local)
      _ -> DateTime.to_date(now)
    end
  end
end
