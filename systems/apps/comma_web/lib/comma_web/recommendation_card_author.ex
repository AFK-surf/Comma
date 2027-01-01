defmodule CommaWeb.RecommendationCardAuthor do
  @moduledoc """
  Second-stage LLM call that authors structured decision briefs for already-selected
  member Routine items.

  Runs only over the selected items (never the full candidate pool), reads bounded
  live provider link state (`ProactiveEvidence.linked/5` with `web: false`) strictly
  through managed GitHub/Slack sources recorded in `run.member_subjects`,
  deterministically suppresses native GitHub open-work items and failed CI runs
  proven terminal, passes sanitized `linked` state and `itemTime` to Stage 2 so
  obsolete cross-source requests are suppressed while post-merge follow-ups remain,
  validates each item independently so one malformed brief never fails the briefing,
  and stamps server-verified `deliveryMode` capabilities instead of trusting model claims.
  """

  require Logger
  alias Comma.{RecommendationContract, RecommendationDraft, RecommendationMemberSelection}
  alias CommaWeb.{ProactiveEvidence, RecommendationMemberRead, RecommendationRenderer}
  alias SalixAgent.{DependencyJob, GroupContext, LLM, ModelChoice}

  @max_tokens 4_096
  @min_budget_ms 5_000
  @linked_max_budget_ms 6_000
  @linked_min_budget_ms 500
  @linked_concurrency 6
  @linked_items_limit 18
  @max_quote_chars 900
  @delivery_modes ~w(send send_as_bot draft prepare)
  @option_effects ~w(reply task)
  @open_github_work_relations ~w(
    review_requested_from_you
    assigned_to_you
    authored_by_you
    mentioned_you
  )
  @github_pr_or_issue_re ~r<github\.com/([\w.-]+/[\w.-]+)/(?:pull|issues)/(\d+)>
  @github_run_re ~r<github\.com/([\w.-]+/[\w.-]+)/actions/runs/(\d+)>
  @slack_permalink_re ~r<archives/[CG][A-Z0-9]+/p(\d+)>

  @gmail_send_scopes ~w(https://www.googleapis.com/auth/gmail.send)
  @gmail_draft_scopes ~w(
    https://www.googleapis.com/auth/gmail.drafts.create
    https://www.googleapis.com/auth/gmail.compose
    https://www.googleapis.com/auth/gmail.modify
  )
  @outlook_send_scopes ~w(Mail.Send https://graph.microsoft.com/Mail.Send)
  @outlook_draft_scopes ~w(Mail.ReadWrite https://graph.microsoft.com/Mail.ReadWrite)

  @instructions """
  You author concise decision cards for a member's Home "To decide" queue.
  Each input item was already selected from the member's connected apps.

  Your job for EACH item:
  1. Decide whether the item genuinely requires a concrete decision or action from the member right now (`decisionNeeded: true`) or is already resolved / no longer actionable / purely informational / FYI / status / receipt / newsletter (`decisionNeeded: false`).
     - When `linked` is present, it holds live status fetched right now for links referenced by the item (GitHub PRs/issues, GitHub Actions runs, Slack thread/channel follow-ups). Always trust `linked` over static `excerpt`.
     - Set `decisionNeeded: false` when `linked` shows the requested action is already settled: e.g., a pre-merge review, screenshot sign-off, or merge-approval request whose referenced PR/issue is already `merged` or `closed`, a failed CI run that already succeeded on a newer attempt, or a Slack thread whose replies (when not `truncated`) show the member already replied (`owner_replied: true`) or the request was already answered/resolved in `latest` messages.
     - Keep `decisionNeeded: true` when the message asks for a post-merge follow-up (whether sent after merge or sent before merge saying to release, deploy, or follow up once the PR merges), or when another referenced PR/issue is still open.
  2. When `decisionNeeded` is `false`, omit `understanding` and set `options` to `[]` so the item stays out of the decision queue.
  3. When `decisionNeeded` is `true`:
     - Write `understanding` (1 concise sentence, ideally <= 90 characters, max 160 characters): state ONLY the missing context or exact choice needed right now. Do NOT repeat the title, channel name, or draft text, do NOT quote raw text verbatim, and do NOT include unverified URLs, deadlines, or facts absent from the item.
     - Provide 1 to 3 concrete `options` adapted to the item's actual content:
       * Simple email/message reply: 1 option (`effect: "reply"`) with a ready-to-edit `draft` written in the member's voice (natural, concise, ready to send).
       * Multi-way decision (e.g. "ship today or wait for fix?", "option A vs B"): 2–3 distinct options, each with a concise `label` (<= 24 chars when possible) and its own `draft` or clear action.
       * Delegation / investigation / follow-up task (e.g. failing CI check, review PR, triage issue): 1 option (`effect: "task"`) with a concise `label` and optional editable `draft` instruction for Comma.
     - Never promise delivery mechanics in `label` (the server adds the verified send/draft/prepare button verb separately). Keep `label` focused on the choice itself (e.g. "Ship today", "Wait for fix", "Reply confirming Friday", "Inspect failing CI").
     - Do not invent URLs, people, dates, or commitments not supported by the input item.

  Return ONLY one JSON object matching `contentSchema`, with no surrounding text or Markdown fences.
  """

  @doc "Minimum remaining run budget required to attempt card authoring."
  def min_budget_ms, do: @min_budget_ms

  @doc """
  Resolves verified reply delivery capability per `sourceId` from local OAuth binding
  records without making external network calls. Unknown or unverified write scopes
  always degrade to `"prepare"`.
  """
  def delivery_modes(%{"default_group_id" => group_id}, %{sources: sources})
      when is_binary(group_id) and is_list(sources) do
    Map.new(sources, fn source ->
      mode = resolve_source_delivery_mode(group_id, source)
      {source["connectionId"], mode}
    end)
  end

  def delivery_modes(_workspace, _profile), do: %{}

  defp resolve_source_delivery_mode(group_id, %{"kind" => "managed_oauth"} = source) do
    case Salix.Control.OAuthBindings.get_detail(group_id, source["connectionId"]) do
      {:ok, %{"status" => "active"} = detail} ->
        delivery_mode_for_source(source, detail["scopes"] || [], detail["metadata"] || %{})

      _ ->
        "prepare"
    end
  rescue
    _ -> "prepare"
  end

  defp resolve_source_delivery_mode(_group_id, source),
    do: delivery_mode_for_source(source, [], %{})

  @doc "Pure mapping from a source record and its locally verified OAuth scopes to a delivery mode."
  def delivery_mode_for_source(source, scopes, metadata \\ %{})
      when is_map(source) and is_list(scopes) and is_map(metadata) do
    toolkit = source["toolkit"] || source["appId"]
    kind = source["kind"]

    cond do
      toolkit == "slack" and kind == "im_connect" and "chat:write" in scopes ->
        "send_as_bot"

      toolkit == "slack" and kind == "managed_oauth" and "chat:write" in scopes ->
        if is_binary(metadata["bot_user_id"]) and not is_binary(metadata["authed_user_id"]),
          do: "send_as_bot",
          else: "send"

      toolkit in ~w(feishu lark) and "im:message:send_as_bot" in scopes ->
        "send_as_bot"

      toolkit == "gmail" and Enum.any?(@gmail_send_scopes, &(&1 in scopes)) ->
        "send"

      toolkit == "gmail" and Enum.any?(@gmail_draft_scopes, &(&1 in scopes)) ->
        "draft"

      toolkit == "outlook" and Enum.any?(@outlook_send_scopes, &(&1 in scopes)) ->
        "send"

      toolkit == "outlook" and Enum.any?(@outlook_draft_scopes, &(&1 in scopes)) ->
        "draft"

      true ->
        "prepare"
    end
  end

  @doc """
  Authors structured briefs for selected member items. Returns `{:ok, result, meta}` where
  `result` has `:briefs` (`%{prompt_id => brief}`) and `:suppressed_ids` (`MapSet` of
  explicitly non-actionable or live-settled item IDs).
  """
  def author(
        workspace,
        model,
        profile,
        run,
        context,
        draft,
        delivery_modes,
        evidence,
        timeout_ms,
        opts \\ []
      )

  def author(
        workspace,
        model,
        profile,
        run,
        context,
        draft,
        delivery_modes,
        evidence,
        timeout_ms,
        opts
      )
      when is_map(draft) and is_integer(timeout_ms) and timeout_ms >= @min_budget_ms and
             is_list(opts) do
    selected = draft["selected"] || []
    entries = resolve_selected_entries(selected, context)

    if entries == [] do
      {:ok, %{briefs: %{}, suppressed_ids: MapSet.new()},
       %{"briefDurationMs" => 0, "briefCount" => 0, "suppressedCount" => 0}}
    else
      started = SystemsClock.monotonic_time(:millisecond)
      linked_budget_ms = min(@linked_max_budget_ms, max(timeout_ms - @min_budget_ms, 0))
      linked_by_id = fetch_live_linked(workspace, profile, run, entries, linked_budget_ms)

      {auto_suppressed_entries, active_entries} =
        Enum.split_with(entries, fn {id, _rec, candidate, source} ->
          settled_by_linked?(
            Map.put_new(candidate, "toolkit", source["toolkit"]),
            Map.get(linked_by_id, id, [])
          )
        end)

      auto_suppressed = MapSet.new(auto_suppressed_entries, &elem(&1, 0))
      items = build_authoring_items(active_entries, context, delivery_modes, linked_by_id)

      cond do
        items == [] ->
          {:ok, %{briefs: %{}, suppressed_ids: auto_suppressed},
           %{
             "briefDurationMs" => SystemsClock.monotonic_time(:millisecond) - started,
             "briefCount" => 0,
             "suppressedCount" => MapSet.size(auto_suppressed),
             "liveSuppressedCount" => MapSet.size(auto_suppressed)
           }}

        true ->
          llm_timeout_ms = timeout_ms - (SystemsClock.monotonic_time(:millisecond) - started)

          if llm_timeout_ms < @min_budget_ms do
            fallback_or_error(
              run,
              auto_suppressed,
              started,
              {:error, :insufficient_budget}
            )
          else
            run_authoring_llm(
              workspace,
              model,
              profile,
              run,
              items,
              auto_suppressed,
              context,
              delivery_modes,
              evidence,
              llm_timeout_ms,
              started,
              opts
            )
          end
      end
    end
  end

  def author(
        _workspace,
        _model,
        _profile,
        _run,
        _context,
        _draft,
        _modes,
        _evidence,
        _timeout_ms,
        _opts
      ),
      do: {:error, :insufficient_budget}

  defp run_authoring_llm(
         workspace,
         model,
         profile,
         run,
         items,
         auto_suppressed,
         context,
         delivery_modes,
         evidence,
         llm_timeout_ms,
         started,
         opts
       ) do
    locale = context[:locale] || Comma.Accounts.locale(profile.user_id)
    selected_ids = MapSet.new(items, & &1["id"])

    dispatch = fn active_model, remaining_ms ->
      dispatch_authoring_llm(
        workspace,
        active_model,
        run,
        items,
        selected_ids,
        context,
        delivery_modes,
        evidence,
        locale,
        remaining_ms
      )
    end

    llm_result =
      if Keyword.get(opts, :fallback, false) == true do
        CommaWeb.ProactiveModel.run_with_fallback(
          workspace,
          llm_timeout_ms,
          dispatch,
          caller: "recommendation_card_author",
          agent_id: RecommendationRenderer.agent_id(workspace, run),
          primary_model: model
        )
      else
        dispatch.(model, llm_timeout_ms)
      end

    case llm_result do
      {:ok, %{briefs: briefs, suppressed_ids: llm_suppressed}, meta} ->
        suppressed = MapSet.union(auto_suppressed, llm_suppressed)

        {:ok, %{briefs: briefs, suppressed_ids: suppressed},
         meta
         |> Map.put("suppressedCount", MapSet.size(suppressed))
         |> Map.put("liveSuppressedCount", MapSet.size(auto_suppressed))}

      {:error, _reason} = error ->
        fallback_or_error(run, auto_suppressed, started, error)
    end
  end

  defp dispatch_authoring_llm(
         workspace,
         model,
         run,
         items,
         selected_ids,
         context,
         delivery_modes,
         evidence,
         locale,
         llm_timeout_ms
       ) do
    tenant_id = workspace["salix_tenant_id"]
    {require_free?, clean_model} = CommaWeb.ProactiveModel.unwrap_free_router_fallback(model)

    with {:ok, llm_opts} <- ModelChoice.resolve_llm(clean_model, tenant_id),
         llm_opts =
           CommaWeb.ProactiveModel.put_free_router_requirement(llm_opts, require_free?),
         {:ok, group} <- GroupContext.get(workspace["default_group_id"], tenant_id),
         {:ok, job} <-
           DependencyJob.start(
             :llm,
             tenant_id,
             fn ->
               request(
                 workspace,
                 run,
                 items,
                 selected_ids,
                 context,
                 delivery_modes,
                 evidence,
                 locale,
                 llm_opts,
                 RecommendationRenderer.ensure_billing_tenant_id(
                   group["billing_owner"] || %{},
                   tenant_id
                 )
               )
             end,
             timeout_ms: llm_timeout_ms
           ) do
      case DependencyJob.yield(job, :infinity) do
        {:ok, result} -> result
        {:exit, {:dependency_timeout, :llm}} -> {:error, :model_timed_out}
        {:exit, _reason} -> {:error, :model_request_failed}
        nil -> {:error, :model_timed_out}
      end
    end
  end

  defp fallback_or_error(run, auto_suppressed, started, {:error, reason} = error) do
    if MapSet.size(auto_suppressed) > 0 do
      Logger.warning(
        "routine_card_authoring_fallback " <>
          Jason.encode!(%{
            "runId" => run.id,
            "reason" => reason |> inspect(limit: 2) |> String.slice(0, 160),
            "liveSuppressedCount" => MapSet.size(auto_suppressed)
          })
      )

      {:ok, %{briefs: %{}, suppressed_ids: auto_suppressed},
       %{
         "briefDurationMs" => SystemsClock.monotonic_time(:millisecond) - started,
         "briefCount" => 0,
         "suppressedCount" => MapSet.size(auto_suppressed),
         "liveSuppressedCount" => MapSet.size(auto_suppressed)
       }}
    else
      error
    end
  end

  @doc """
  Deterministically identifies native GitHub items whose live `linked` provider
  state proves the requested work is already terminal:

  1. Direct GitHub open-work PR/issue items (`review_requested_from_you`,
     `assigned_to_you`, `authored_by_you`, `mentioned_you`) whose own PR/issue
     is now `merged` or `closed`.
  2. Direct GitHub `failed_in_your_repo` Actions runs whose latest attempt now
     has `conclusion: "success"`.

  Cross-source messages (Slack, Feishu, mail) referencing a GitHub PR/issue are
  never dropped deterministically here: they may ask for a post-merge follow-up
  and are evaluated by Stage 2 with both message text and live `linked` state.
  """
  def settled_by_linked?(candidate, linked)
      when is_map(candidate) and is_list(linked) and linked != [] do
    toolkit = candidate["toolkit"]

    direct_github_open_work_closed?(toolkit, candidate, linked) or
      direct_github_run_passed?(toolkit, candidate, linked)
  end

  def settled_by_linked?(_candidate, _linked), do: false

  defp direct_github_open_work_closed?("github", candidate, linked) do
    with true <- candidate["relationship"] in @open_github_work_relations,
         {:ok, key} <- github_pr_or_issue_key(candidate["url"]) do
      Enum.any?(linked, fn entry ->
        entry["kind"] in ~w(github_pull_request github_issue) and
          github_pr_or_issue_key(entry["url"]) == {:ok, key} and
          terminal_github_issue?(entry)
      end)
    else
      _ -> false
    end
  end

  defp direct_github_open_work_closed?(_toolkit, _candidate, _linked), do: false

  defp direct_github_run_passed?("github", candidate, linked) do
    with "failed_in_your_repo" <- candidate["relationship"],
         {:ok, key} <- github_run_key(candidate["url"]) do
      Enum.any?(linked, fn entry ->
        entry["kind"] == "github_actions_run" and
          github_run_key(entry["url"]) == {:ok, key} and
          entry["conclusion"] == "success"
      end)
    else
      _ -> false
    end
  end

  defp direct_github_run_passed?(_toolkit, _candidate, _linked), do: false

  defp terminal_github_issue?(entry),
    do: entry["merged"] == true or entry["state"] == "closed"

  defp candidate_timestamp_ms(candidate) do
    RecommendationDraft.origin_timestamp_ms(candidate["facts"]) ||
      slack_permalink_timestamp_ms(candidate["url"])
  end

  defp slack_permalink_timestamp_ms(url) when is_binary(url) do
    with [_, digits] <- Regex.run(@slack_permalink_re, url),
         true <- byte_size(digits) > 6,
         {secs_str, micros_str} = String.split_at(digits, -6),
         {secs, ""} <- Integer.parse(secs_str),
         {micros, ""} <- Integer.parse(micros_str),
         true <- secs >= 1_000_000_000 do
      secs * 1_000 + div(micros, 1_000)
    else
      _ -> nil
    end
  end

  defp slack_permalink_timestamp_ms(_url), do: nil

  defp github_pr_or_issue_key(url) when is_binary(url) do
    case Regex.run(@github_pr_or_issue_re, url) do
      [_, repo, number] -> {:ok, {String.downcase(repo), number}}
      _ -> :error
    end
  end

  defp github_pr_or_issue_key(_url), do: :error

  defp github_run_key(url) when is_binary(url) do
    case Regex.run(@github_run_re, url) do
      [_, repo, id] -> {:ok, {String.downcase(repo), id}}
      _ -> :error
    end
  end

  defp github_run_key(_url), do: :error

  @doc """
  Returns the member's enabled managed GitHub/Slack sources whose verified
  subjects were recorded on `run`, keeping every source that contributes live
  link evidence inside publication and display identity fencing.
  """
  def live_evidence_sources(%{sources: sources}, %{member_subjects: subjects})
      when is_list(sources) and is_map(subjects) do
    Enum.filter(sources, fn source ->
      source["enabled"] == true and
        source["kind"] == "managed_oauth" and
        source["appId"] in ~w(github slack) and
        is_map(Map.get(subjects, source["connectionId"]))
    end)
  end

  def live_evidence_sources(_profile, _run), do: []

  defp fetch_live_linked(workspace, profile, run, entries, budget_ms)
       when is_integer(budget_ms) and budget_ms >= @linked_min_budget_ms do
    case live_evidence_sources(profile, run) do
      [] ->
        %{}

      live_sources ->
        capped = Enum.take(entries, @linked_items_limit)
        deadline = RecommendationMemberRead.deadline(budget_ms)

        capped
        |> SystemsClock.async_stream(
          fn {id, _rec, candidate, source} ->
            matter = Map.put_new(candidate, "toolkit", source["toolkit"])

            linked =
              try do
                ProactiveEvidence.linked(workspace, profile.user_id, live_sources, matter,
                  web: false,
                  deadline: deadline,
                  expected_subjects: run.member_subjects
                )
              rescue
                _ -> []
              end

            {id, linked}
          end,
          max_concurrency: @linked_concurrency,
          timeout: budget_ms + 500,
          on_timeout: :kill_task,
          ordered: true
        )
        |> Enum.reduce(%{}, fn
          {:ok, {id, [_ | _] = linked}}, acc -> Map.put(acc, id, linked)
          _, acc -> acc
        end)
    end
  end

  defp fetch_live_linked(_workspace, _profile, _run, _entries, _budget_ms), do: %{}

  @doc "Builds the model messages for card authoring."
  def messages(items, locale, now) when is_list(items) do
    [
      %{
        role: "system",
        content: with_language(@instructions, locale)
      },
      %{
        role: "user",
        content:
          Jason.encode!(
            Jason.OrderedObject.new([
              {"outputLanguage", output_language(locale)},
              {"contentSchema", response_schema()},
              {"currentTime", DateTime.to_iso8601(now)},
              {"items", items}
            ])
          )
      }
    ]
  end

  @doc """
  Parses and validates a card-authoring model response independently per item.

  - Explicitly valid `"decisionNeeded" => false` suppresses that item from the deck.
  - Valid `"decisionNeeded" => true` produces a sanitized brief stamped with the
    server-owned `deliveryMode` and verified against per-source URL evidence.
  - Malformed or URL-violating single items drop only their own brief (fail-open
    to PR1 card rendering without failing the briefing).
  """
  def parse_response(text, selected_ids, context, delivery_modes, evidence)
      when is_binary(text) and is_map(context) and is_map(delivery_modes) and is_map(evidence) do
    with {:ok, %{"briefs" => entries}} when is_list(entries) <- RecommendationDraft.decode(text) do
      {briefs, suppressed} =
        Enum.reduce(entries, {%{}, MapSet.new()}, fn entry, {briefs, suppressed} ->
          classify_entry(
            entry,
            selected_ids,
            context,
            delivery_modes,
            evidence,
            briefs,
            suppressed
          )
        end)

      {:ok, %{briefs: briefs, suppressed_ids: suppressed}}
    else
      _ -> {:error, :invalid_brief_response}
    end
  end

  def parse_response(_text, _selected_ids, _context, _delivery_modes, _evidence),
    do: {:error, :invalid_brief_response}

  defp classify_entry(
         %{"id" => id, "decisionNeeded" => false},
         selected_ids,
         _context,
         _delivery_modes,
         _evidence,
         briefs,
         suppressed
       )
       when is_binary(id) do
    if MapSet.member?(selected_ids, id) do
      {Map.delete(briefs, id), MapSet.put(suppressed, id)}
    else
      {briefs, suppressed}
    end
  end

  defp classify_entry(
         %{"id" => id, "decisionNeeded" => true} = entry,
         selected_ids,
         context,
         delivery_modes,
         evidence,
         briefs,
         suppressed
       )
       when is_binary(id) do
    with true <- MapSet.member?(selected_ids, id),
         false <- MapSet.member?(suppressed, id),
         %{"sourceId" => source_id} <- context.references[id],
         {:ok, brief} <- sanitize_brief(entry, Map.get(delivery_modes, source_id, "prepare")),
         allowed_urls = MapSet.new(Map.get(evidence, source_id, [])),
         true <- MapSet.subset?(RecommendationContract.http_urls(brief), allowed_urls) do
      {Map.put(briefs, id, brief), suppressed}
    else
      _ -> {briefs, suppressed}
    end
  end

  defp classify_entry(
         _entry,
         _selected_ids,
         _context,
         _delivery_modes,
         _evidence,
         briefs,
         suppressed
       ),
       do: {briefs, suppressed}

  defp sanitize_brief(entry, delivery_mode) when delivery_mode in @delivery_modes do
    with {:ok, understanding} <- clean_prose(entry["understanding"], 360),
         raw_options when is_list(raw_options) <- entry["options"],
         options = raw_options |> Enum.flat_map(&sanitize_option/1) |> Enum.take(3),
         true <- options != [] do
      {:ok,
       %{
         "understanding" => understanding,
         "deliveryMode" => delivery_mode,
         "options" => options
       }}
    else
      _ -> :error
    end
  end

  defp sanitize_brief(_entry, _delivery_mode), do: :error

  defp sanitize_option(%{"label" => label, "effect" => effect} = option)
       when effect in @option_effects do
    case clean_single_line(label, 60) do
      {:ok, clean_label} ->
        base = %{"label" => clean_label, "effect" => effect}

        case option["draft"] do
          draft when is_binary(draft) ->
            case clean_multiline(draft, 1_200) do
              {:ok, clean_draft} -> [Map.put(base, "draft", clean_draft)]
              :error -> [base]
            end

          _ ->
            [base]
        end

      :error ->
        []
    end
  end

  defp sanitize_option(_option), do: []

  defp clean_prose(value, max) when is_binary(value) do
    trimmed = value |> String.replace(~r/\s+/u, " ") |> String.trim()

    if trimmed != "" and String.length(trimmed) <= max and
         not Regex.match?(~r/\\[nr]|<\/?a[\s>]/i, trimmed) do
      {:ok, trimmed}
    else
      :error
    end
  end

  defp clean_prose(_value, _max), do: :error

  defp clean_single_line(value, max) when is_binary(value) do
    trimmed = value |> String.replace(~r/\s+/u, " ") |> String.trim()
    if trimmed != "" and String.length(trimmed) <= max, do: {:ok, trimmed}, else: :error
  end

  defp clean_single_line(_value, _max), do: :error

  defp clean_multiline(value, max) when is_binary(value) do
    trimmed = value |> String.replace("\r\n", "\n") |> String.trim()
    if trimmed != "" and String.length(trimmed) <= max, do: {:ok, trimmed}, else: :error
  end

  defp resolve_selected_entries(selected, context) do
    candidates = Map.new(RecommendationMemberSelection.candidates(context), &{&1["id"], &1})

    selected
    |> Enum.uniq_by(& &1["id"])
    |> Enum.flat_map(fn
      %{"id" => id, "recommendation" => rec} when is_binary(id) and is_binary(rec) ->
        case candidates[id] do
          %{} = candidate ->
            source = context.sources[candidate["source"]] || %{}
            [{id, rec, candidate, source}]

          _ ->
            []
        end

      _ ->
        []
    end)
  end

  defp build_authoring_items(entries, context, delivery_modes, linked_by_id) do
    Enum.map(entries, fn {id, rec, candidate, source} ->
      source_id = get_in(context.references, [id, "sourceId"])
      facts = candidate["facts"] || %{}
      quote = candidate["quote"] || %{}

      excerpt =
        [
          candidate["excerpt"],
          get_in(candidate, ["context", "text"])
        ]
        |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
        |> Enum.join("\n")
        |> Comma.ProviderDisplay.humanize_text(facts)
        |> String.slice(0, @max_quote_chars)

      item_time =
        with ms when is_integer(ms) <- candidate_timestamp_ms(candidate),
             {:ok, dt} <- DateTime.from_unix(ms, :millisecond) do
          DateTime.to_iso8601(dt)
        else
          _ -> nil
        end

      linked =
        linked_by_id
        |> Map.get(id, [])
        |> format_linked_for_model()

      %{
        "id" => id,
        "app" => source["appName"] || source["toolkit"] || "Source",
        "toolkit" => source["toolkit"],
        "title" => Comma.ProviderDisplay.humanize_text(candidate["title"] || "", facts),
        "recommendation" => rec,
        "relationship" => candidate["relationship"],
        "channel" => Comma.ProviderDisplay.channel_label(source["toolkit"], facts["channelName"]),
        "author" => quote["author"],
        "itemTime" => item_time,
        "deliveryMode" => Map.get(delivery_modes, source_id, "prepare"),
        "excerpt" => excerpt,
        "linked" => linked
      }
      |> Enum.reject(fn {_k, v} -> v in [nil, "", []] end)
      |> Map.new()
    end)
  end

  # Strip raw cross-source URLs from `linked` summaries before passing them to
  # the card-authoring LLM so the model cannot copy an un-evidenced URL into
  # `understanding` or `draft` and fail the per-source URL boundary check.
  @doc false
  def format_linked_for_model(linked) when is_list(linked) do
    linked
    |> Enum.flat_map(fn
      %{"kind" => kind} = entry when kind in ~w(github_pull_request github_issue) ->
        ref =
          case github_pr_or_issue_key(entry["url"]) do
            {:ok, {repo, number}} -> "#{repo}##{number}"
            :error -> nil
          end

        [
          entry
          |> Map.take(~w(kind title state merged draft author merged_at closed_at))
          |> then(&if(ref, do: Map.put(&1, "ref", ref), else: &1))
          |> Map.reject(fn {_k, v} -> is_nil(v) or v == "" end)
        ]

      %{"kind" => "github_actions_run"} = entry ->
        ref =
          case github_run_key(entry["url"]) do
            {:ok, {repo, id}} -> "#{repo}@run/#{id}"
            :error -> nil
          end

        [
          entry
          |> Map.take(~w(kind name status conclusion attempt updated_at))
          |> then(&if(ref, do: Map.put(&1, "ref", ref), else: &1))
          |> Map.reject(fn {_k, v} -> is_nil(v) or v == "" end)
        ]

      %{"kind" => "slack_thread"} = entry ->
        [
          entry
          |> Map.take(~w(kind channel replies owner_replied latest truncated))
          |> Map.reject(fn {_k, v} -> is_nil(v) or v == "" end)
        ]

      %{"kind" => "slack_channel_after"} = entry ->
        [
          entry
          |> Map.take(~w(kind channel messages owner_replied first owner_reply truncated))
          |> Map.reject(fn {_k, v} -> is_nil(v) or v == "" end)
        ]

      _ ->
        []
    end)
  end

  def format_linked_for_model(_linked), do: []

  defp request(
         workspace,
         run,
         items,
         selected_ids,
         context,
         delivery_modes,
         evidence,
         locale,
         llm_opts,
         billing
       ) do
    messages = messages(items, locale, SystemsClock.utc_now())

    llm_opts =
      llm_opts
      |> Enum.map(fn {key, value} -> {to_string(key), value} end)
      |> Map.new()
      |> Map.put("max_tokens", @max_tokens)
      |> Map.put("billing_context", billing)
      |> Map.put("entrypoint", "comma_recommendation_briefs")
      |> Map.put("actor_type", "system")
      |> Map.put("model_purpose", :proactive)
      |> Map.put("prompt_caching", false)
      |> Map.delete("response_format")

    started = SystemsClock.monotonic_time(:millisecond)

    identity =
      [
        agent_id: RecommendationRenderer.agent_id(workspace, run),
        round_id: run.id <> ":briefs",
        tenant_id: workspace["salix_tenant_id"]
      ]
      |> maybe_put_session_id(workspace)

    output_received = SystemsRuntime.Atomics.new(1, [])

    on_delta = fn _delta ->
      SystemsRuntime.Atomics.put(output_received, 1, 1)
      :ok
    end

    result = LLM.complete_stream(messages, [], on_delta, llm_opts, identity)

    duration_ms = SystemsClock.monotonic_time(:millisecond) - started

    if match?({:error, _}, result) and SystemsRuntime.Atomics.get(output_received, 1) != 0 do
      {:error, {:model_error, "stream_interrupted_after_output"}}
    else
      with {:ok, text, meta} <- RecommendationRenderer.content(result),
           {:ok, parsed} <-
             parse_response(text, selected_ids, context, delivery_modes, evidence) do
        {:ok, parsed,
         %{
           "briefDurationMs" => duration_ms,
           "briefInputBytes" => byte_size(Jason.encode!(messages)),
           "briefCount" => map_size(parsed.briefs),
           "suppressedCount" => MapSet.size(parsed.suppressed_ids),
           "briefUsage" =>
             Map.take(meta["usage"] || %{}, ~w(prompt_tokens completion_tokens total_tokens))
         }}
      end
    end
  end

  defp maybe_put_session_id(identity, workspace) when is_map(workspace) do
    case workspace["id"] || workspace["router_agent_id"] do
      ws_key when is_binary(ws_key) and ws_key != "" ->
        Keyword.put(identity, :session_id, "proactive:card_author:" <> ws_key)

      _ ->
        identity
    end
  end

  defp maybe_put_session_id(identity, _workspace), do: identity

  defp response_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["briefs"],
      "properties" => %{
        "briefs" => %{
          "type" => "array",
          "items" => %{
            "type" => "object",
            "additionalProperties" => false,
            "required" => ["id", "decisionNeeded", "options"],
            "properties" => %{
              "id" => %{"type" => "string", "minLength" => 1, "maxLength" => 128},
              "decisionNeeded" => %{"type" => "boolean"},
              "understanding" => %{"type" => "string", "minLength" => 1, "maxLength" => 360},
              "options" => %{
                "type" => "array",
                "maxItems" => 3,
                "items" => %{
                  "type" => "object",
                  "additionalProperties" => false,
                  "required" => ["label", "effect"],
                  "properties" => %{
                    "label" => %{"type" => "string", "minLength" => 1, "maxLength" => 60},
                    "effect" => %{"type" => "string", "enum" => @option_effects},
                    "draft" => %{"type" => "string", "minLength" => 1, "maxLength" => 1_200}
                  }
                }
              }
            }
          }
        }
      }
    }
  end

  defp with_language(instructions, locale) do
    language = if Comma.Locale.zh?(locale), do: "Simplified Chinese", else: "English"

    """
    Output language: #{language}. Write `understanding`, every option `label`, and every `draft`
    in #{language}, whatever language the source messages use (unless a reply draft is clearly
    addressed to someone writing in another language, in which case match the recipient's language
    for `draft` while keeping `understanding` and `label` in #{language}). Keep person names,
    product names, identifiers and code exactly as written.
    """ <>
      instructions <>
      "Finally, check that `understanding` and every `label` are in #{language}.\n"
  end

  defp output_language(locale), do: if(Comma.Locale.zh?(locale), do: "zh-CN", else: "en")
end
