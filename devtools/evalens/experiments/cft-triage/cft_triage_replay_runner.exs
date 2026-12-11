# Runs Evalens CFT Triage scenarios through production Elixir modules:
# - `group_triage`: SalixWeb.GroupTriageEvaluator.system_prompt/1 and decision/1, then
#   SalixIM.GroupTriage.validate/4
# - `worker_participation`: SalixAgent.SlackParticipationPrompt + SalixIM.Triage.Investigation.valid_decision?/1
# - `native_evaluator`: Salix.Bindings.TriageEvaluator.evaluate/2
#
# `--force-layer group_triage` replays `worker_participation` snapshots on Group Triage.
# The Worker and native modules are resolved at run time, so `group_triage` replays keep
# working after they are removed.
#
# This is the Elixir executor of `runner.ts` and `replay-cft-triage.ts`. It accepts only
# payloads that `CftScenarioPayloadSchema` in `dataset.ts` (the single input contract)
# has already validated: one payload (`--input <payload.json>`) or a JSON array of
# payloads (`--batch-payloads <payloads.json>`).

Application.ensure_all_started(:jason)
Application.ensure_all_started(:req)

defmodule EvalensCftProvider do
  def complete(messages, _tools, opts) do
    base_url = Map.get(opts, "base_url") || Map.get(opts, :base_url)
    model = Map.get(opts, "model") || Map.get(opts, :model) || "codex"
    before_send = Map.get(opts, :before_send)

    payload = %{
      "model" => model,
      "messages" =>
        Enum.map(messages, fn m ->
          role = Map.get(m, :role) || Map.get(m, "role") || "user"
          role_str = if to_string(role) == "summary", do: "system", else: to_string(role)
          content = Map.get(m, :content) || Map.get(m, "content") || ""
          %{"role" => role_str, "content" => content}
        end)
    }

    payload_bytes = Jason.encode!(payload)
    if is_function(before_send, 1), do: before_send.(payload_bytes)

    url = String.trim_trailing(base_url, "/") <> "/chat/completions"

    case Req.post(url, body: payload_bytes, headers: [{"content-type", "application/json"}], receive_timeout: 120_000, retry: :transient, max_retries: 2) do
      {:ok, %Req.Response{status: 200, body: %{"choices" => [%{"message" => %{"content" => text}} | _]}}}
      when is_binary(text) and text != "" ->
        {:final, text}

      {:ok, %Req.Response{status: 200, body: body}} ->
        {:error, {:invalid_completion_envelope, body}}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:http_status, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end
end

defmodule EvalensCftTriageRunner do
  alias SalixAgent.SlackParticipationPrompt
  alias SalixIM.GroupTriage
  alias SalixWeb.GroupTriageEvaluator

  @worker_investigation SalixIM.Triage.Investigation
  @native_evaluator Salix.Bindings.TriageEvaluator
  @worker_product_decision SalixIM.Triage.ProductDecision
  @worker_product_obligation SalixIM.Triage.ProductObligation
  @worker_slack_effect_adapter SalixIM.Triage.SlackEffectAdapter

  # Ordered as `SalixIM.GroupTriage` lists its silence reasons; the CFT schema enum.
  @valid_silence_reasons ~w(
    already_handled no_useful_addition insufficient_evidence ambient_chatter no_actionable_request
    already_answered stale_or_changed outside_authority low_confidence duplicate worker_pending
  )

  def main(argv) do
    {opts, _, _} =
      OptionParser.parse(argv,
        strict: [
          input: :string,
          batch_payloads: :string,
          out: :string,
          model: :string,
          base_url: :string,
          revision: :string,
          concurrency: :integer,
          force_layer: :string
        ]
      )

    force_layer =
      case Keyword.get(opts, :force_layer) do
        nil -> nil
        "group_triage" -> "group_triage"
        other -> raise "unsupported --force-layer #{inspect(other)} (only group_triage)"
      end

    out_path = Keyword.fetch!(opts, :out)
    model = Keyword.get(opts, :model, "codex")
    base_url = Keyword.get(opts, :base_url) || System.fetch_env!("CFT_TRIAGE_EVAL_BASE_URL")
    revision = Keyword.get(opts, :revision, "HEAD")
    concurrency = Keyword.get(opts, :concurrency, 4)

    cond do
      Keyword.has_key?(opts, :input) ->
        payload = opts |> Keyword.fetch!(:input) |> File.read!() |> Jason.decode!()
        ensure_required_modules!([payload], force_layer)
        start_observation_store()
        obs = run_payload(payload, force_layer, base_url, model)
        File.write!(out_path, Jason.encode!(%{"observation" => obs}))

      Keyword.has_key?(opts, :batch_payloads) ->
        [_ | _] = payloads = opts |> Keyword.fetch!(:batch_payloads) |> File.read!() |> Jason.decode!()
        ensure_required_modules!(payloads, force_layer)
        start_observation_store()

        observations =
          payloads
          |> Task.async_stream(
            fn payload ->
              id = payload_id(payload)
              obs = run_payload(payload, force_layer, base_url, model)
              IO.puts(:stderr, "[cft-runner] done #{id} -> #{obs["communicationKind"]}(d=#{obs["delegationCount"]}) in #{obs["latencyMs"]}ms")
              obs
            end,
            max_concurrency: concurrency,
            timeout: 180_000,
            ordered: true
          )
          |> Enum.map(fn
            {:ok, obs} -> obs
            {:exit, reason} -> raise "batch worker crashed: #{inspect(reason)}"
          end)

        File.write!(
          out_path,
          Jason.encode!(%{
            "revision" => revision,
            "model" => model,
            "observations" => observations
          })
        )

      true ->
        raise "Either --input or --batch-payloads is required"
    end
  end

  # Production adapters read their default expression context from the observation
  # store; an empty in-memory store gives the default for a chat with no observations.
  defp start_observation_store do
    if Code.ensure_loaded?(SalixStore.S3.Fake) and is_nil(Process.whereis(SalixStore.S3.Fake)) do
      {:ok, _pid} = SalixStore.S3.Fake.start_link()
    end

    :ok
  end

  defp payload_id(%{"layer" => "worker_participation", "worker" => w}), do: w["itemId"]
  defp payload_id(%{"layer" => "native_evaluator", "native" => n}), do: n["itemId"]
  defp payload_id(%{"layer" => "group_triage", "groupTriage" => g}), do: g["itemId"]

  defp run_payload(%{"layer" => "group_triage", "groupTriage" => scenario}, _force, base_url, model),
    do: run_group_triage(scenario, base_url, model)

  defp run_payload(%{"layer" => "worker_participation", "worker" => worker}, "group_triage", base_url, model),
    do: worker |> project_worker_to_group_triage() |> run_group_triage(base_url, model)

  defp run_payload(%{"layer" => layer} = payload, "group_triage", _base_url, _model),
    do: raise("--force-layer group_triage cannot replay #{layer} item #{payload_id(payload)}")

  defp run_payload(%{"layer" => "worker_participation", "worker" => worker}, nil, base_url, model) do
    investigation = legacy_module!(@worker_investigation)
    t0 = System.monotonic_time(:millisecond)
    system_prompt = build_worker_system_prompt()
    user_prompt = build_worker_user_prompt(worker)

    messages = [
      %{role: "system", content: system_prompt},
      %{role: "user", content: user_prompt}
    ]

    prompt_bytes = byte_size(system_prompt) + byte_size(user_prompt)

    raw_text =
      case EvalensCftProvider.complete(messages, [], %{"base_url" => base_url, "model" => model}) do
        {:final, text} -> text
        {:error, reason} -> raise "worker_participation provider error for #{worker["itemId"]}: #{inspect(reason)}"
      end

    result =
      with {:ok, decision} <- parse_json_object(raw_text),
           true <- apply(investigation, :valid_decision?, [decision]) || {:error, :invalid_decision},
           :ok <- worker_completion_check(worker, decision) do
        {:ok, decision}
      end

    latency_ms = max(System.monotonic_time(:millisecond) - t0, 0)

    case result do
      {:ok, decision} ->
        normalize_worker_observation(worker["itemId"], decision, true, prompt_bytes, latency_ms)

      # A non-empty answer that breaks the contract is a recorded failure, as on the
      # other layers.
      {:error, reason} ->
        %{
          "itemId" => worker["itemId"],
          "layer" => "worker_participation",
          "communicationKind" => "silence",
          "silenceReason" => "low_confidence",
          "explanation" => "contract_validation_failed:#{inspect(reason)}",
          "delegationCount" => 0,
          "delegationTasks" => [],
          "contextCandidates" => [],
          "validationPassed" => false,
          "promptBytes" => prompt_bytes,
          "llmCalls" => 1,
          "latencyMs" => latency_ms
        }
    end
  end

  # The rest of `SalixIM.Triage.Investigation.completion_payload/2` and
  # `valid_completion_source?/1`: context candidates against the snapshot's source
  # refs, recheck binding, and the reaction target and emoji authority.
  defp worker_completion_check(worker, decision) do
    messages = worker["messages"] || []
    message_refs = Enum.map(messages, & &1["sourceRef"])
    refs = message_refs ++ Enum.map(worker["contextSources"] || [], & &1["sourceRef"])
    candidates = Map.get(decision, "context_candidates", [])

    with true <-
           apply(legacy_module!(@worker_product_decision), :valid_context_candidates?, [candidates, refs]) ||
             {:error, :invalid_triage_context_candidates},
         {:ok, _bound} <-
           apply(legacy_module!(@worker_product_obligation), :bind_recheck_context, [
             candidates,
             worker["recheckContextRefs"] || [],
             refs
           ]) do
      worker_reaction_check(worker, decision, message_refs)
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_triage_context_candidates}
    end
  end

  # Production reacts to exactly one source message: the newest message of the
  # frozen target thread (`SlackEffectAdapter.reaction_target/1`). A frozen expression
  # context authorizes only its allowed emojis; without one, only the default set.
  defp worker_reaction_check(worker, %{"kind" => "reaction"} = decision, message_refs) do
    emoji = decision["emoji"]
    messages = worker["messages"] || []

    [workspace_id, channel_id, thread_ts] =
      case Regex.run(~r/\Aslack:\/\/([^\/]+)\/([^\/]+)\/([^\/]+)\/[^\/]+\z/, hd(messages)["sourceRef"],
             capture: :all_but_first
           ) do
        [ws, ch, thread] -> [ws, worker["channelId"] || ch, worker["threadTs"] || thread]
        nil -> [nil, nil, nil]
      end

    target_payload = %{
      "target" => %{"workspace_id" => workspace_id, "channel_id" => channel_id, "thread_ts" => thread_ts},
      "communication" => decision,
      "target_cutoff" => %{"event_message_timestamps" => Enum.map(messages, & &1["messageTs"])}
    }

    adapter = legacy_module!(@worker_slack_effect_adapter)

    target_ok? =
      match?([ref] when is_binary(ref), decision["source_refs"]) and
        hd(decision["source_refs"]) in message_refs and
        match?({:ok, _}, apply(adapter, :reaction_target, [target_payload]))

    authority_ok? =
      case worker["expressionContext"] do
        %{"allowedEmojis" => allowed} -> is_binary(emoji) and emoji in allowed
        nil -> apply(adapter, :validate_reaction_authority, [%{}, emoji]) == :ok
      end

    if target_ok? and authority_ok?, do: :ok, else: {:error, :invalid_product_obligation}
  end

  defp worker_reaction_check(_worker, _decision, _message_refs), do: :ok

  defp run_payload(%{"layer" => "native_evaluator", "native" => native}, nil, base_url, model) do
    t0 = System.monotonic_time(:millisecond)
    model_input = native["modelInput"] || %{}

    unless is_binary(model_input["canonical_snapshot_bytes"]) do
      raise "native_evaluator item #{native["itemId"]} missing modelInput.canonical_snapshot_bytes"
    end

    eval_opts = [
      provider: EvalensCftProvider,
      provider_name: "evalens-openai",
      provider_opts: %{
        "protocol" => "openai",
        "base_url" => base_url,
        "api_key" => "local",
        "model" => model
      },
      transport_receipt: fn payload_bytes ->
        %{
          payload_sha256: :crypto.hash(:sha256, payload_bytes) |> Base.encode16(case: :lower),
          request_count: 1
        }
      end
    ]

    latency_fn = fn -> max(System.monotonic_time(:millisecond) - t0, 0) end

    case apply(legacy_module!(@native_evaluator), :evaluate, [model_input, eval_opts]) do
      {:ok, decision, proof} ->
        prompt_bytes =
          if is_binary(proof["provider_payload_bytes"]),
            do: byte_size(proof["provider_payload_bytes"]),
            else: byte_size(model_input["canonical_snapshot_bytes"])

        normalize_native_observation(native["itemId"], decision, true, prompt_bytes, latency_fn.())

      {:error, {:provider_error, reason}} ->
        raise "native_evaluator provider error for #{native["itemId"]}: #{inspect(reason)}"

      {:error, reason} ->
        # Model failed strict TriageEvaluator contract validation; record explicitly as validationPassed=false.
        %{
          "itemId" => native["itemId"],
          "layer" => "native_evaluator",
          "communicationKind" => "silence",
          "silenceReason" => "low_confidence",
          "explanation" => "contract_validation_failed:#{inspect(reason)}",
          "delegationCount" => 0,
          "delegationTasks" => [],
          "contextCandidates" => [],
          "validationPassed" => false,
          "promptBytes" => byte_size(model_input["canonical_snapshot_bytes"]),
          "llmCalls" => 1,
          "latencyMs" => latency_fn.()
        }
    end
  end

  # Loads the legacy modules a batch needs before its first model call.
  defp ensure_required_modules!(payloads, force_layer) do
    layers = MapSet.new(payloads, & &1["layer"])

    if force_layer != "group_triage" and MapSet.member?(layers, "worker_participation") do
      legacy_module!(@worker_investigation)
      legacy_module!(@worker_product_decision)
      legacy_module!(@worker_product_obligation)
      legacy_module!(@worker_slack_effect_adapter)
      legacy_module!(SlackParticipationPrompt)
    end

    if MapSet.member?(layers, "native_evaluator"), do: legacy_module!(@native_evaluator)
    :ok
  end

  defp legacy_module!(module) do
    if Code.ensure_loaded?(module),
      do: module,
      else: raise("#{inspect(module)} is not available in this revision; replay with --force-layer group_triage")
  end

  ## Group Triage

  # The production silence reasons: the candidates that `GroupTriage.validate/1` accepts.
  defp group_silence_reasons do
    Enum.filter(@valid_silence_reasons, fn reason ->
      match?({:ok, _}, GroupTriage.validate(%{"kind" => "silence", "reason_code" => reason}))
    end)
  end

  defp run_group_triage(scenario, base_url, model) do
    t0 = System.monotonic_time(:millisecond)

    case group_coordination(scenario) do
      {:silence, reason} ->
        %{
          "itemId" => scenario["itemId"],
          "layer" => "group_triage",
          "communicationKind" => "silence",
          "silenceReason" => reason,
          "delegationCount" => 0,
          "delegationTasks" => [],
          "contextCandidates" => [],
          "validationPassed" => true,
          "promptBytes" => 0,
          "llmCalls" => 0,
          "latencyMs" => max(System.monotonic_time(:millisecond) - t0, 0)
        }

      {:ok, session} ->
        evaluate_group_triage(scenario, session, base_url, model, t0)
    end
  end

  # A Slack batch consults the still.fail sessions on its thread before
  # evaluation (`SalixIM.GroupTriage.Slack.coordination/3`): the scenario's
  # `stillfailCoordination` stands for the session it found, and the
  # production function decides whether the batch stays silent or which
  # state the evaluator hears. Other providers have no such step.
  defp group_coordination(%{"provider" => "slack"} = scenario) do
    batch = %{
      group_id: "evalens",
      chat_id: scenario["chatId"] || scenario["chatName"],
      thread_key: scenario["threadKey"] || "",
      target_message_id: List.last(scenario["messages"])["messageId"],
      messages_json: Enum.map(scenario["messages"], &%{"text" => &1["text"]})
    }

    root = if batch.thread_key == "", do: batch.target_message_id, else: batch.thread_key
    thread = "SLACK/#{batch.chat_id}/#{root}"

    rows =
      case scenario["stillfailCoordination"] do
        %{"disposition" => "defer_silence_already_handled"} ->
          [%{thread: thread, status: "in_progress", attention: nil, labels: []}]

        %{"disposition" => "surface_blocker_with_follow_up"} = coordination ->
          [
            %{
              thread: thread,
              status: "in_progress",
              attention: "need",
              labels: List.wrap(coordination["cardKind"] && "card:" <> coordination["cardKind"])
            }
          ]

        _none_on_this_thread ->
          []
      end

    SalixIM.GroupTriage.Slack.coordination(batch, %{}, station_tasks: fn _group -> rows end)
  end

  defp group_coordination(_scenario), do: {:ok, nil}

  defp evaluate_group_triage(scenario, session, base_url, model, t0) do
    item_id = scenario["itemId"]

    request =
      scenario
      |> group_triage_request()
      |> put_present("stillfail_session", session)

    system_prompt = GroupTriageEvaluator.system_prompt(request)
    user_prompt = Jason.encode!(request)

    messages = [
      %{role: "system", content: system_prompt},
      %{role: "user", content: user_prompt}
    ]

    raw_text =
      case EvalensCftProvider.complete(messages, [], %{"base_url" => base_url, "model" => model}) do
        {:final, text} -> text
        {:error, reason} -> raise "group_triage provider error for #{item_id}: #{inspect(reason)}"
      end

    expression_context = request["expression_context"]

    result =
      with {:ok, decision} <- GroupTriageEvaluator.decision(raw_text) do
        GroupTriage.validate(
          decision,
          group_triage_batch(scenario, request),
          group_triage_adapter(scenario["provider"]),
          expression_context
        )
      end

    base = %{
      "itemId" => item_id,
      "layer" => "group_triage",
      "delegationCount" => 0,
      "delegationTasks" => [],
      "contextCandidates" => [],
      "validationPassed" => true,
      "promptBytes" => byte_size(system_prompt) + byte_size(user_prompt),
      "llmCalls" => 1,
      "latencyMs" => max(System.monotonic_time(:millisecond) - t0, 0)
    }

    case result do
      {:ok, validated} ->
        base
        |> Map.put("contextCandidates", Enum.map(validated.context_candidates, &group_candidate/1))
        |> Map.merge(group_decision_fields(validated))

      {:error, reason} ->
        Map.merge(base, %{
          "communicationKind" => "silence",
          "silenceReason" => "low_confidence",
          "explanation" => "contract_validation_failed:#{inspect(reason)}",
          "validationPassed" => false
        })
    end
  end

  defp group_decision_fields(%{kind: "silence", reason_code: reason}),
    do: %{"communicationKind" => "silence", "silenceReason" => reason}

  defp group_decision_fields(%{kind: "reaction", emoji_type: emoji}),
    do: %{"communicationKind" => "reaction", "reactionEmoji" => emoji}

  defp group_decision_fields(%{kind: "reply", text: text}),
    do: %{"communicationKind" => "reply", "replyText" => text}

  defp group_decision_fields(%{kind: "delegate", task_title: title, task_prompt: prompt}),
    do: %{
      "communicationKind" => "silence",
      "delegationCount" => 1,
      "delegationTasks" => ["#{title}: #{prompt}"]
    }

  defp group_candidate(candidate) do
    Map.take(candidate, ~w(kind subject value confidence))
  end

  # The request `SalixIM.GroupTriage` passes to its evaluator for this batch.
  defp group_triage_request(scenario) do
    messages = Enum.map(scenario["messages"], &evaluator_message/1)
    expression_context = group_expression_context(Map.put_new(scenario, "expressionContext", nil))

    %{
      "provider" => scenario["provider"],
      "capabilities" => %{"thread_escalation" => scenario["threadEscalation"]},
      "chat_name" => scenario["chatName"],
      "in_thread" => scenario["inThread"] == true,
      "target_message_id" => List.last(messages)["message_id"],
      "recent_context" => Enum.map(scenario["recentContext"] || [], &evaluator_message/1),
      "messages" => messages,
      "allowed_emoji" => List.wrap(expression_context["allowed_emojis"]),
      "expression_context" => expression_context,
      "silence_reasons" => group_silence_reasons()
    }
    |> put_present("team_context", group_team_context(scenario["teamContext"]))
    |> put_present("team_knowledge", scenario["teamKnowledge"])
  end

  defp evaluator_message(message) do
    %{
      "message_id" => message["messageId"],
      "sender_name" => message["senderName"],
      "text" => message["text"],
      "sent_at_ms" => message["sentAtMs"]
    }
    |> put_present("reply_to_message_id", message["replyToMessageId"])
  end

  # An omitted context is the production adapter's default for a chat with no
  # observations (Slack: the standard palette, as with an unreadable emoji
  # catalog). An explicit `allowedEmojis: []` allows no emoji.
  defp group_expression_context(%{"expressionContext" => nil} = scenario) do
    batch = %{
      provider: scenario["provider"],
      connect_id: "evalens",
      chat_id: scenario["chatId"] || scenario["chatName"],
      target_message_id: List.last(scenario["messages"])["messageId"],
      messages_json: []
    }

    group_triage_adapter(scenario["provider"]).expression_context(batch, %{}, [], [])
  end

  defp group_expression_context(%{"expressionContext" => ctx}) when is_map(ctx) do
    %{"allowed_emojis" => ctx["allowedEmojis"] || []}
    |> put_present("guidance", ctx["guidance"])
  end

  # Production `team_context` carries only the Group's name and description.
  defp group_team_context(nil), do: nil

  defp group_team_context(ctx) do
    case Map.take(ctx, ~w(name description)) do
      empty when map_size(empty) == 0 -> nil
      taken -> taken
    end
  end

  # The batch fields `GroupTriage.validate/4` reads to ground `context_candidates`.
  defp group_triage_batch(scenario, request) do
    %{
      provider: scenario["provider"],
      connect_id: "evalens",
      chat_id: scenario["chatId"] || scenario["chatName"],
      messages_json:
        Enum.map(request["messages"], &Map.put(&1, "sender_id", &1["sender_name"]))
    }
  end

  # Every provider validates emojis with its production adapter.
  defp group_triage_adapter(provider), do: SalixIM.GroupTriage.Adapter.for(provider)

  defp project_worker_to_group_triage(worker) do
    messages = worker["messages"] || []
    thread_ts = worker["threadTs"]

    team_knowledge =
      for source <- worker["contextSources"] || [],
          source["kind"] in ["project_fact", "decision"],
          is_binary(source["subject"]) and source["subject"] != "",
          is_binary(source["value"]) and source["value"] != "" do
        Map.take(source, ~w(kind subject value))
      end

    recent_context =
      (get_in(worker, ["channelContext", "before"]) || [])
      |> Enum.with_index()
      |> Enum.map(fn {m, index} ->
        %{
          "messageId" => m["ts"] || "context-#{index}",
          "senderName" => m["user"] || m["actorKind"],
          "actorKind" => m["actorKind"],
          "text" => m["text"]
        }
        |> put_present("sentAtMs", m["ts"] && slack_ts_ms(m["ts"]))
      end)

    %{
      "itemId" => worker["itemId"],
      "provider" => "slack",
      "chatName" => worker["channelId"] || "slack",
      "inThread" => is_binary(thread_ts) and Enum.any?(messages, &(&1["messageTs"] != thread_ts)),
      "threadEscalation" => "task_thread",
      "teamKnowledge" => team_knowledge,
      "recentContext" => recent_context,
      "messages" =>
        Enum.map(messages, fn m ->
          %{
            "messageId" => m["messageTs"],
            "senderName" => m["displayName"] || m["actorId"] || m["actorKind"],
            "actorKind" => m["actorKind"],
            "text" => m["text"],
            "sentAtMs" => slack_ts_ms(m["messageTs"])
          }
        end)
    }
    |> put_present("chatId", worker["channelId"])
    |> put_present("threadKey", thread_ts)
    |> put_present("expressionContext", worker["expressionContext"])
    |> put_present("stillfailCoordination", worker["stillfailCoordination"])
  end

  defp slack_ts_ms(ts) do
    case Float.parse(ts) do
      {seconds, ""} -> trunc(seconds * 1000)
      _ -> raise "worker message ts #{inspect(ts)} is not a Slack timestamp"
    end
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, _key, []), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  ## Worker participation (legacy)

  defp build_worker_system_prompt do
    # `function_exported?/3` is false for a module that is not loaded yet (a cold BEAM).
    Code.ensure_loaded!(SlackParticipationPrompt)

    protocol =
      if function_exported?(SlackParticipationPrompt, :triage_investigation_instructions, 0) do
        SlackParticipationPrompt.triage_investigation_instructions()
      else
        SlackParticipationPrompt.worker_instructions()
      end

    """
    #{protocol}

    ## Offline Replay Completion Format

    All authorized source reads (`read_source`, `read_context`, and any bounded workspace lookup findings) are already provided in the user message below. Do NOT attempt tool calls.
    Decide the exact `decision` JSON object that you would pass to `im_api.internal.triage.complete`.
    Return ONLY one raw JSON object (no markdown fences, no commentary) matching one of:
    - {"kind":"reply","text":"...","source_refs":["<ref>"]} (optional "context_candidates":[...])
    - {"kind":"reaction","emoji":"<allowed_emoji>","source_refs":["<one_ref>"]} (optional "context_candidates":[...])
    - {"kind":"silence","reason_code":"already_handled|no_useful_addition|insufficient_evidence","reason":"...","source_refs":["<ref>"]} (optional "context_candidates":[...])
    Copy source_refs strictly from the provided messages or context_sources.
    """
  end

  defp build_worker_user_prompt(worker) do
    snapshot = %{
      "channel_id" => worker["channelId"],
      "thread_ts" => worker["threadTs"],
      "target_route" => worker["targetRoute"] || "none",
      "is_scheduled_recheck" => worker["isRecheck"] == true,
      "recheck_context_refs" => worker["recheckContextRefs"] || [],
      "task_command" => worker["taskCommand"],
      "messages" => worker["messages"] || [],
      "channel_context" => worker["channelContext"],
      "stillfail_coordination" => worker["stillfailCoordination"],
      "context_sources" => worker["contextSources"] || [],
      "workspace_findings" => worker["workspaceFindings"] || [],
      "expression_context" => worker["expressionContext"]
    }

    "Frozen CFT Triage Worker snapshot:\n" <> Jason.encode!(snapshot, pretty: true)
  end

  defp parse_json_object(raw_text) do
    trimmed = String.trim(raw_text)

    json =
      cond do
        String.starts_with?(trimmed, "{") ->
          trimmed

        match = Regex.named_captures(~r/```(?:json)?[ \t]*\r?\n(?<json>\{[\s\S]*?\})\r?\n```/i, trimmed) ->
          match["json"]

        match = Regex.run(~r/\{[\s\S]*\}/, trimmed) ->
          hd(match)

        true ->
          nil
      end

    case json && Jason.decode(json) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:error, :invalid_model_answer}
    end
  end

  defp normalize_worker_observation(item_id, decision, valid?, prompt_bytes, latency_ms) do
    kind = decision["kind"]
    silence_reason = normalize_silence_reason(decision["reason_code"])
    candidates = normalize_candidates(decision["context_candidates"])

    compact(%{
      "itemId" => item_id,
      "layer" => "worker_participation",
      "communicationKind" => kind,
      "silenceReason" => if(kind == "silence", do: silence_reason || "no_useful_addition"),
      "replyText" => if(kind == "reply", do: decision["text"]),
      "reactionEmoji" => if(kind == "reaction", do: decision["emoji"]),
      "explanation" => if(kind == "silence", do: decision["reason"]),
      "delegationCount" => 0,
      "delegationTasks" => [],
      "contextCandidates" => candidates,
      "validationPassed" => valid?,
      "promptBytes" => prompt_bytes,
      "llmCalls" => 1,
      "latencyMs" => latency_ms
    })
  end

  defp normalize_native_observation(item_id, decision, valid?, prompt_bytes, latency_ms) do
    comm = decision["communication"] || %{}
    kind = comm["kind"] || "silence"
    delegs = decision["delegations"] || []
    candidates = normalize_candidates(decision["context_candidates"])

    compact(%{
      "itemId" => item_id,
      "layer" => "native_evaluator",
      "communicationKind" => kind,
      "silenceReason" => if(kind == "silence", do: normalize_silence_reason(comm["reason"])),
      "replyText" => if(kind == "reply", do: comm["text"]),
      "reactionEmoji" => if(kind == "reaction", do: comm["emoji"]),
      "explanation" => if(kind == "silence", do: comm["explanation"]),
      "delegationCount" => length(delegs),
      "delegationTasks" => Enum.map(delegs, &to_string(&1["task"] || "")),
      "contextCandidates" => candidates,
      "validationPassed" => valid?,
      "promptBytes" => prompt_bytes,
      "llmCalls" => 1,
      "latencyMs" => latency_ms
    })
  end


  defp normalize_silence_reason(r) when r in @valid_silence_reasons, do: r
  defp normalize_silence_reason(_), do: nil

  defp normalize_candidates(list) when is_list(list) do
    Enum.flat_map(list, fn
      %{"kind" => kind, "subject" => subject, "value" => value} = c
      when kind in ~w(project_fact decision follow_up follow_up_resolution) ->
        conf = if c["confidence"] == "explicit", do: "explicit", else: "inferred"

        entry =
          compact(%{
            "kind" => kind,
            "subject" => to_string(subject),
            "value" => to_string(value),
            "confidence" => conf,
            "followUpBasis" => c["follow_up_basis"],
            "recheckAfterHours" =>
              if(is_integer(c["recheck_after_hours"]) and c["recheck_after_hours"] > 0,
                do: c["recheck_after_hours"]
              ),
            "resolutionBasis" => c["resolution_basis"]
          })

        [entry]

      _ ->
        []
    end)
  end

  defp normalize_candidates(_), do: []

  defp compact(map), do: Map.reject(map, fn {_k, v} -> is_nil(v) end)
end

EvalensCftTriageRunner.main(System.argv())
