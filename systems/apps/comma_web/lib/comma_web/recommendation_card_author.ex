defmodule CommaWeb.RecommendationCardAuthor do
  @moduledoc """
  Second-stage LLM call that authors structured decision briefs for already-selected
  member Routine items.

  Runs only over the selected items (never the full candidate pool), validates each
  item independently so one malformed brief never fails the briefing, stamps
  server-verified `deliveryMode` capabilities instead of trusting model claims, and
  returns the set of explicitly non-actionable (`decisionNeeded: false`) item IDs
  so pure FYI items do not pop up in the Home decision deck.
  """

  alias Comma.{RecommendationContract, RecommendationDraft, RecommendationMemberSelection}
  alias CommaWeb.RecommendationRenderer
  alias SalixAgent.{DependencyJob, GroupContext, LLM, ModelChoice}

  @max_tokens 4_096
  @min_budget_ms 5_000
  @max_quote_chars 900
  @delivery_modes ~w(send send_as_bot draft prepare)
  @option_effects ~w(reply task)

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
  1. Decide whether the item genuinely requires a concrete decision or action from the member right now (`decisionNeeded: true`) or is purely informational / FYI / status / receipt / newsletter with no concrete choice to make (`decisionNeeded: false`).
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
  explicitly non-actionable item IDs).
  """
  def author(workspace, model, profile, run, context, draft, delivery_modes, evidence, timeout_ms)
      when is_map(draft) and is_integer(timeout_ms) and timeout_ms >= @min_budget_ms do
    selected = draft["selected"] || []
    items = build_authoring_items(selected, context, delivery_modes)

    if items == [] do
      {:ok, %{briefs: %{}, suppressed_ids: MapSet.new()},
       %{"briefDurationMs" => 0, "briefCount" => 0, "suppressedCount" => 0}}
    else
      tenant_id = workspace["salix_tenant_id"]
      locale = Comma.Accounts.locale(profile.user_id)
      selected_ids = MapSet.new(items, & &1["id"])

      with {:ok, llm_opts} <- ModelChoice.resolve_llm(model, tenant_id),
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
                   group["billing_owner"] || %{}
                 )
               end,
               timeout_ms: timeout_ms
             ) do
        case DependencyJob.yield(job, :infinity) do
          {:ok, result} -> result
          {:exit, {:dependency_timeout, :llm}} -> {:error, :model_timed_out}
          {:exit, _reason} -> {:error, :model_request_failed}
          nil -> {:error, :model_timed_out}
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
        _timeout_ms
      ),
      do: {:error, :insufficient_budget}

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
          Jason.encode!(%{
            "outputLanguage" => output_language(locale),
            "currentTime" => DateTime.to_iso8601(now),
            "items" => items,
            "contentSchema" => response_schema()
          })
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

  defp build_authoring_items(selected, context, delivery_modes) do
    candidates = Map.new(RecommendationMemberSelection.candidates(context), &{&1["id"], &1})

    selected
    |> Enum.uniq_by(& &1["id"])
    |> Enum.flat_map(fn
      %{"id" => id, "recommendation" => rec} when is_binary(id) and is_binary(rec) ->
        case candidates[id] do
          %{} = candidate ->
            source = context.sources[candidate["source"]] || %{}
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

            item =
              %{
                "id" => id,
                "app" => source["appName"] || source["toolkit"] || "Source",
                "toolkit" => source["toolkit"],
                "title" => Comma.ProviderDisplay.humanize_text(candidate["title"] || "", facts),
                "recommendation" => rec,
                "relationship" => candidate["relationship"],
                "channel" =>
                  Comma.ProviderDisplay.channel_label(source["toolkit"], facts["channelName"]),
                "author" => quote["author"],
                "deliveryMode" => Map.get(delivery_modes, source_id, "prepare"),
                "excerpt" => excerpt
              }
              |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
              |> Map.new()

            [item]

          _ ->
            []
        end

      _ ->
        []
    end)
  end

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
      |> Map.delete("response_format")

    started = SystemsClock.monotonic_time(:millisecond)

    result =
      LLM.complete_stream(messages, [], fn _delta -> :ok end, llm_opts,
        agent_id: RecommendationRenderer.agent_id(workspace, run),
        round_id: run.id <> ":briefs",
        tenant_id: workspace["salix_tenant_id"]
      )

    duration_ms = SystemsClock.monotonic_time(:millisecond) - started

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
    language = if locale == "zh-CN", do: "Simplified Chinese", else: "English"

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

  defp output_language("zh-CN"), do: "zh-CN"
  defp output_language(_), do: "en"
end
