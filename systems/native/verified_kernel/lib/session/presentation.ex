defmodule SalixVerifiedKernel.Session.Presentation do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Activity, Data, Effect, Json, Replies}
  alias SalixVerifiedKernel.Session.Query.Repair, as: RepairQuery
  alias SalixVerifiedKernel.Session.Query.Reply, as: ReplyQuery
  alias SalixVerifiedKernel.Session.Query.State, as: StateQuery

  @sensitive_fields [
    "source_refs",
    "reason",
    "failed_tool_calls",
    "pending_external_callback_tool_calls",
    "failed_llm_call",
    "input",
    "output",
    "error_class",
    "error_message",
    "guidance_reason",
    "repair_outcome",
    "provider_meta"
  ]

  @private_header "[private diagnostic]\n"

  @repair_guidance "A private tool failure occurred in this activation, so end_turn cannot settle yet. " <>
                     "Do not call end_turn again immediately: first run a clean tool call (retry, inspect, " <>
                     "or send a clean user-facing reply without exposing internal diagnostics), then call end_turn once it succeeds."

  @waiting_guidance "These people in this activation have no reply yet, and no Task carries their request (`waiting`). " <>
                      "Ending the turn does not continue their requests later. Reply to each of them (end_turn's reply answers one), " <>
                      "or create a Task for a request with im_api.internal.task.create naming its source_message_id. " <>
                      "To leave someone deliberately without a reply, end with no_reply: true and name each such person's " <>
                      "source_message_id in declined_source_message_ids; a bare no_reply declines only the single person waiting. " <>
                      "Use outcome=blocked with a reason when nothing can progress: each of them then gets a runtime notice. " <>
                      "A Task card that is owed must be posted."

  def set(data, key, item) do
    Data.put(
      data,
      if(is_map(data) and Map.has_key?(data, key), do: key, else: Data.to_existing_atom!(key)),
      item
    )
  end

  def drop(data, keys) do
    Enum.reduce(keys, data, fn key, acc ->
      acc |> Data.remove_atom_key(key) |> Data.remove(key)
    end)
  end

  defp take_graphemes(raw, limit) when is_binary(raw) and is_integer(limit) do
    if limit <= 0 do
      {"", 0}
    else
      list = raw |> String.graphemes() |> Enum.take(limit)
      {IO.iodata_to_binary(list), length(list)}
    end
  end

  defp take_mixed(raw, offset, limit, run, acc) do
    size = byte_size(raw)

    if offset >= size do
      {kept, _} = take_graphemes(IO.iodata_to_binary(run), limit)
      acc <> kept
    else
      first = :binary.at(raw, offset)

      width =
        cond do
          first < 128 -> 1
          first < 224 -> 2
          first < 240 -> 3
          true -> 4
        end

      if offset + width <= size and String.valid?(binary_part(raw, offset, width)) do
        chunk = binary_part(raw, offset, width)
        take_mixed(raw, offset + width, limit, [run, chunk], acc)
      else
        {kept, count} = take_graphemes(IO.iodata_to_binary(run), limit)
        next_acc = acc <> kept

        if count >= limit do
          next_acc
        else
          byte = binary_part(raw, offset, 1)
          take_mixed(raw, offset + 1, limit - count - 1, [], next_acc <> byte)
        end
      end
    end
  end

  def summary(value) do
    case RepairQuery.present_string(value) do
      raw when is_binary(raw) ->
        if String.valid?(raw) do
          {kept, _} = take_graphemes(raw, 512)
          kept
        else
          take_mixed(raw, 0, 512, [], <<>>)
        end

      _ ->
        nil
    end
  end

  def required?({:repair_required, _}), do: true
  def required?(_), do: false

  def model_only?(result) do
    is_map(result) and RepairQuery.string_value(result, "diagnostic_visibility") === "model_only"
  end

  def repair_origin?(result) do
    is_map(result) and RepairQuery.string_value(result, "visible_reply_origin") === "repair"
  end

  def user_reportable?(result) do
    is_map(result) and
      RepairQuery.string_value(result, "diagnostic_visibility") === "user_reportable" and
      RepairQuery.present_string(ReplyQuery.policy_value(result, "public_summary")) !== nil
  end

  def private_result?(result) do
    model_only?(result) or (repair_origin?(result) and not user_reportable?(result))
  end

  def label(result) do
    visibility = RepairQuery.string_value(result, "diagnostic_visibility")
    public_summary = summary(ReplyQuery.policy_value(result, "public_summary"))

    if visibility === "user_reportable" and public_summary !== nil do
      result
      |> set("diagnostic_visibility", "user_reportable")
      |> set("public_summary", public_summary)
    else
      vis = if RepairQuery.failure_result?(result), do: "model_only", else: "none"

      result
      |> set("diagnostic_visibility", vis)
      |> drop(["public_summary"])
    end
  end

  def repair_budget do
    configured = Effect.observe({:config, :salix_agent, :visible_reply_repair_budget, 2})
    if is_integer(configured) and configured > 0, do: configured, else: 2
  end

  def failed_transition(attempts) do
    next = Data.add(attempts, 1)
    budget = repair_budget()
    {if(Data.at_most?(budget, next), do: :exhausted, else: :required), next}
  end

  def runtime_message_call?(result) do
    if not is_map(result) or RepairQuery.string_value(result, "status") !== "guidance" do
      false
    else
      name = RepairQuery.string_value(result, "name")

      name in ["get_runtime_message", "help"] or
        RepairQuery.string_value(result, "guidance_reason") === "queued_followup"
    end
  end

  def acceptable?(result) do
    cond do
      RepairQuery.pending_result?(result) ->
        false

      RepairQuery.string_value(result, "repair_outcome") === "contained_scheduled_task_failure" ->
        true

      user_reportable?(result) ->
        true

      true ->
        not model_only?(result) and not RepairQuery.failure_result?(result)
    end
  end

  def runtime_notice_result?(result) do
    if not is_map(result) do
      false
    else
      prefix = "runtime-failure-reply:"
      starts? = fn val -> is_binary(val) and String.starts_with?(val, prefix) end

      starts?.(RepairQuery.string_value(result, "id")) or
        starts?.(RepairQuery.string_value(result, "tool_call_id"))
    end
  end

  def transition(phase, all) do
    results = Enum.reject(all, &(runtime_message_call?(&1) or runtime_notice_result?(&1)))

    case phase do
      :clean ->
        if Enum.any?(results, &private_result?/1), do: {:required, 0}, else: :none

      {:repair_required, attempts} ->
        cond do
          results == [] and all != [] -> {:required, attempts}
          Enum.any?(results, &RepairQuery.pending_result?/1) -> {:required, attempts}
          results != [] and Enum.all?(results, &acceptable?/1) -> :completed
          true -> failed_transition(attempts)
        end

      _ ->
        Effect.fail(:function_clause)
    end
  end

  def transition_events(:none, _session_id, _hwm), do: []

  def transition_events(decision, session_id, hwm) do
    now = div(Data.integer_value(Effect.observe(:time)), 1000)
    base = %{"type" => "visible_reply_repair", "session_id" => session_id, "created_at" => now}

    case decision do
      :completed ->
        [base |> Map.put("status", "completed") |> Map.put("completed_at_hwm", hwm)]

      {:required, attempts} ->
        [
          base
          |> Map.put("attempts", attempts)
          |> Map.put("diagnostic_hwm", hwm)
          |> Map.put("status", "required")
        ]

      {:exhausted, attempts} ->
        public_summary = "I couldn't complete that reply safely. Please try again."
        session_bytes = Data.string_chars!(session_id)
        hwm_bytes = Data.string_chars!(hwm)

        [
          base
          |> Map.put("attempts", attempts)
          |> Map.put("diagnostic_hwm", hwm)
          |> Map.put("status", "exhausted")
          |> Map.put("public_summary", public_summary),
          %{
            "type" => "session_event",
            "session_id" => session_id,
            "event_id" => "visible-reply-repair-exhausted:" <> session_bytes <> ":" <> hwm_bytes,
            "kind" => "visible_reply_repair_exhausted",
            "source" => "internal_runtime",
            "event" => %{
              "issue" => "visible_reply_repair_exhausted",
              "message" => public_summary
            },
            "created_at" => now
          },
          %{"type" => "ack", "session_id" => session_id, "last_ack_message_id" => hwm},
          %{"type" => "status", "session_id" => session_id, "status" => "idle"}
        ]

      _ ->
        Effect.fail(:function_clause)
    end
  end

  def background_exhausted_events(attempts, session_id, hwm) do
    now = div(Data.integer_value(Effect.observe(:time)), 1000)
    session_bytes = Data.string_chars!(session_id)
    hwm_bytes = Data.string_chars!(hwm)

    [
      %{
        "type" => "visible_reply_repair",
        "session_id" => session_id,
        "created_at" => now,
        "status" => "aborted",
        "attempts" => attempts,
        "diagnostic_hwm" => hwm
      },
      %{
        "type" => "session_event",
        "session_id" => session_id,
        "event_id" =>
          "background-visible-reply-repair-aborted:" <> session_bytes <> ":" <> hwm_bytes,
        "kind" => "background_visible_reply_repair_aborted",
        "source" => "internal_runtime",
        "event" => %{
          "issue" => "background_visible_reply_repair_aborted",
          "attempts" => attempts
        },
        "created_at" => now
      },
      %{"type" => "ack", "session_id" => session_id, "last_ack_message_id" => hwm},
      %{"type" => "status", "session_id" => session_id, "status" => "idle"}
    ]
  end

  def preserve_required(facts, session_id, attempts, diagnostic) do
    hwm =
      facts
      |> Map.get("next_hwm")
      |> Data.maximum(Map.get(facts, "repair_diagnostic_hwm"))
      |> Data.maximum(ReplyQuery.non_neg_int(diagnostic))

    events = transition_events({:required, attempts}, session_id, hwm)
    revision = Data.add(Map.get(facts, "repair_revision"), 1)
    Enum.map(events, &Map.put(&1, "revision", revision))
  end

  def async_completion(state, {events_raw, result, diagnostic}) do
    events = Data.as_list(events_raw)

    without_notification =
      Enum.reject(events, fn event ->
        is_map(event) and
          Map.get(event, "type") === "queue_append" and
          Map.get(event, "kind") === "runtime_message"
      end)

    facts = RepairQuery.async_completion_facts(state, result)

    if Data.truthy?(Map.get(facts, "exhausted?")) do
      without_notification
    else
      session_id = Data.field(state, :session_id)
      phase = Map.get(facts, "phase")
      hwm = Map.get(facts, "next_hwm")

      case {phase, Map.get(facts, "scheduled")} do
        {{:repair_required, attempts}, {:scheduled, outcome}} ->
          if outcome === :completed do
            without_notification ++
              [%{"type" => "wait_clear", "session_id" => session_id}] ++
              transition_events(:completed, session_id, hwm) ++
              [
                %{"type" => "ack", "session_id" => session_id, "last_ack_message_id" => hwm},
                %{"type" => "status", "session_id" => session_id, "status" => "idle"}
              ]
          else
            base = if outcome === :pending, do: without_notification, else: events
            base ++ preserve_required(facts, session_id, attempts, diagnostic)
          end

        {:clean, _} ->
          events ++ transition_events(transition(phase, [label(result)]), session_id, hwm)

        {{:repair_required, attempts}, :not_scheduled} ->
          decision = transition(phase, [label(result)])

          extra =
            if decision === :completed do
              transition_events(
                decision,
                session_id,
                Data.maximum(hwm, ReplyQuery.non_neg_int(diagnostic))
              )
            else
              preserve_required(facts, session_id, attempts, diagnostic)
            end

          events ++ extra

        _ ->
          Effect.fail(:function_clause)
      end
    end
  end

  def async_completion(_state, _args), do: Effect.fail(:function_clause)

  def recovered_completion(state, {events_raw, results_raw, hwm}) do
    events = Data.as_list(events_raw)

    if Activity.repair_exhausted?(state) do
      Enum.reject(events, fn event ->
        is_map(event) and
          Map.get(event, "type") === "queue_append" and
          Map.get(event, "kind") === "runtime_message"
      end)
    else
      case Enum.map(Data.as_list(results_raw), &label/1) do
        [] ->
          events

        [first | _] = results ->
          phase = ReplyQuery.phase(state)

          if required?(phase) do
            async_completion(state, {events, first, hwm})
          else
            events ++
              transition_events(transition(phase, results), Data.field(state, :session_id), hwm)
          end
      end
    end
  end

  def recovered_completion(_state, _args), do: Effect.fail(:function_clause)

  def sanitize_public(message) do
    if not is_map(message) or RepairQuery.string_value(message, "role") not in ["tool", "runtime"] do
      message
    else
      cond do
        model_only?(message) ->
          case ReplyQuery.policy_value(message, "content") do
            content when is_binary(content) ->
              if String.starts_with?(content, @private_header),
                do: message,
                else: set(message, "content", @private_header <> content)

            _ ->
              message
          end

        not user_reportable?(message) ->
          message

        true ->
          public_summary = summary(ReplyQuery.policy_value(message, "public_summary"))

          case Json.encode(%{"status" => "error", "public_summary" => public_summary}) do
            content when is_binary(content) ->
              message
              |> set("content", content)
              |> set("summary", public_summary)
              |> drop(@sensitive_fields)

            nil ->
              Effect.fail(:invalid_term)
          end
      end
    end
  end

  def sanitize_context(messages), do: Enum.map(messages, &sanitize_public/1)

  def stamp_origin(result, phase) do
    if not is_map(result) or not required?(phase) do
      result
    else
      result = set(result, "visible_reply_origin", "repair")
      events = ReplyQuery.policy_value(result, "events")

      if not is_list(events) do
        result
      else
        stamped =
          Enum.map(Data.as_list(events), fn event ->
            if is_map(event), do: Map.put(event, "visible_reply_origin", "repair"), else: event
          end)

        set(result, "events", stamped)
      end
    end
  end

  def policy({:valid_response_identity?, args}), do: Replies.valid_response_identity?(args)

  def policy({:valid_terminal_scope?, args}) do
    ids = if is_map(args), do: Map.get(args, "source_message_ids"), else: nil
    conversation = if is_map(args), do: Map.get(args, "conversation_id"), else: nil

    valid_ids? =
      is_list(ids) and ids != [] and
        Enum.all?(ids, &(is_binary(&1) and &1 != "")) and
        Data.uniq(ids) == ids

    is_map(args) and is_binary(conversation) and conversation != "" and valid_ids? and
      Replies.valid_response_identity?(Map.get(args, "response_identity"))
  end

  def policy({:event_phase, args}), do: if(required?(args), do: "repair", else: "clean")

  def policy({:terminal_guidance, {result, reason, phase}}) do
    disclose? = not required?(phase)

    result
    |> Data.put(:content, reason)
    |> Data.put(:error, false)
    |> Data.put(:error_class, nil)
    |> Data.put(:status, "guidance")
    |> Data.put(:diagnostic_visibility, if(disclose?, do: "user_reportable", else: "model_only"))
    |> Data.put(:public_summary, if(disclose?, do: reason, else: nil))
  end

  def policy({:repair_budget, _}), do: repair_budget()
  def policy({:target_tool, args}), do: ReplyQuery.target_tool(args)
  def policy({:label_results, args}), do: Enum.map(Data.as_list(args), &label/1)
  def policy({:stamp_result_origin, {result, phase}}), do: stamp_origin(result, phase)

  def policy({:inherit_result_origin, {result, source}}) do
    if repair_origin?(source), do: stamp_origin(result, {:repair_required, 0}), else: result
  end

  def policy({:pending_origin_patch, args}) do
    if required?(args), do: %{visible_reply_origin: "repair"}, else: %{}
  end

  def policy({:sanitize_activity_calls, {calls, phase}}) do
    if not required?(phase) do
      calls
    else
      Enum.map(Data.as_list(calls), fn call ->
        call |> Data.put(:args, %{}) |> Data.put("args", %{})
      end)
    end
  end

  def policy({:label_result, args}), do: label(args)
  def policy({:model_only_result?, args}), do: model_only?(args)
  def policy({:user_reportable_result?, args}), do: user_reportable?(args)
  def policy({:private_result?, args}), do: private_result?(args)
  def policy({:repair_origin?, args}), do: repair_origin?(args)
  def policy({:repair_required?, args}), do: required?(args)
  def policy({:transition, {phase, results}}), do: transition(phase, Data.as_list(results))

  def policy({:no_tool_transition, :clean}), do: :none
  def policy({:no_tool_transition, {:repair_required, attempts}}), do: failed_transition(attempts)

  def policy({:transition_events, {decision, session_id, hwm}}),
    do: transition_events(decision, session_id, hwm)

  def policy({:sanitize_context, args}), do: sanitize_context(Data.as_list(args))
  def policy(_), do: Effect.fail(:function_clause)

  def contained_failure?(results) do
    scheduled =
      results
      |> Enum.filter(&is_map/1)
      |> Enum.map(&RepairQuery.string_value(&1, "repair_outcome"))
      |> Enum.filter(
        &(&1 in [
            "contained_scheduled_task_failure",
            "scheduled_task_failure_pending",
            "scheduled_task_failure_failed"
          ])
      )

    scheduled != [] and Enum.all?(scheduled, &(&1 === "contained_scheduled_task_failure"))
  end

  def background_origin?(origin) when is_map(origin) do
    provider = StateQuery.pick_text(origin, "provider")
    actor = StateQuery.pick_text(origin, "source_actor_type")
    kind = StateQuery.pick_text(origin, "conversation_kind")

    cond do
      kind === "agent_task" -> false
      provider in ["loop", "schedule"] -> actor in [nil, "", "system"]
      true -> provider === "internal" and actor === "system"
    end
  end

  def background_origin?(_origin), do: false

  def all_origins(message) do
    single = StateQuery.pick(message, "trusted_origin")
    many = Data.wrap(StateQuery.pick(message, "trusted_origins"))
    if(single === nil, do: [], else: [single]) ++ many
  end

  def background_only_activation?(state) do
    last_ack = Data.default(Data.field(state, :last_ack_message_id), 0)

    wakeable =
      state
      |> Data.field(:messages)
      |> Data.wrap()
      |> Enum.filter(fn message ->
        id = StateQuery.message_id(message)
        role = StateQuery.pick(message, "role")
        no_wake_atom = Data.access!(message, :no_wake)
        no_wake_text = Data.access!(message, "no_wake")

        Data.greater?(id, last_ack) and role in ["user", "runtime"] and
          no_wake_atom !== true and no_wake_text not in [true, "true"]
      end)

    wakeable != [] and
      Enum.all?(wakeable, fn message ->
        origins = all_origins(message)
        origins != [] and Enum.all?(origins, &background_origin?/1)
      end)
  end

  def background_silent_allowed?(state) do
    ReplyQuery.blocking_obligation_count(state) == 0 and background_only_activation?(state)
  end

  def silent_background_settle?(state, silent?) do
    silent? and background_silent_allowed?(state)
  end

  def repair_transition(state, {:exhausted, attempts}, session_id, hwm) do
    if background_silent_allowed?(state) do
      {background_exhausted_events(attempts, session_id, hwm), true}
    else
      {transition_events({:exhausted, attempts}, session_id, hwm), false}
    end
  end

  def repair_transition(_state, decision, session_id, hwm) do
    {transition_events(decision, session_id, hwm), false}
  end

  def people_of(open_list) do
    Enum.reject(open_list, &(Replies.obligation_value(&1, "kind") === "task_card"))
  end

  def silenced_entries(people, []) do
    if length(people) == 1, do: people, else: []
  end

  def silenced_entries(people, named) do
    Enum.filter(people, fn entry ->
      entry
      |> Replies.obligation_value("source_message_ids")
      |> Data.wrap()
      |> Enum.any?(&(&1 in named))
    end)
  end

  def declined_as(sid, key, ids) do
    %{
      "type" => "provider_reply_obligation_resolved",
      "session_id" => sid,
      "obligation_key" => key,
      "outcome" => "declined",
      "source_message_ids" => ids
    }
  end

  def fully_declined([], silenced), do: silenced

  def fully_declined(named, silenced) do
    Enum.filter(silenced, fn entry ->
      entry
      |> Replies.obligation_value("source_message_ids")
      |> Data.wrap()
      |> Enum.all?(&(&1 in named))
    end)
  end

  def declined_ids(named, entry) do
    sources = Data.wrap(Replies.obligation_value(entry, "source_message_ids"))
    if named == [], do: sources, else: Enum.filter(sources, &(&1 in named))
  end

  def declined_events(session_id, named, open_list) do
    resolutions =
      Enum.map(open_list, fn entry ->
        declined_as(session_id, Map.get(entry, "key"), declined_ids(named, entry))
      end)

    fact =
      if open_list == [] do
        []
      else
        [
          %{
            "type" => "session_event",
            "session_id" => session_id,
            "kind" => "activation_sources_declined",
            "source" => "internal_runtime",
            "event" => %{
              "obligation_keys" => Enum.map(open_list, &Map.get(&1, "key")),
              "source_message_ids" =>
                Enum.flat_map(
                  open_list,
                  &Data.wrap(Replies.obligation_value(&1, "source_message_ids"))
                )
            }
          }
        ]
      end

    resolutions ++ fact
  end

  def blocked_fact(session_id, hwm) do
    %{
      "type" => "session_event",
      "session_id" => session_id,
      "kind" => "turn_blocked",
      "event" => %{"assistant_id" => hwm}
    }
  end

  def output_preparation(state, args) do
    {phase, terminal, silent?, named} =
      case args do
        {phase, terminal} ->
          {phase, terminal, false, []}

        {phase, terminal, silent} ->
          {phase, terminal, Data.truthy?(silent), []}

        {phase, terminal, silent, named} ->
          {phase, terminal, Data.truthy?(silent), Data.wrap(named)}

        _ ->
          Effect.fail(:function_clause)
      end

    repair? = required?(phase)

    silent_settle? =
      if repair? and terminal === "done",
        do: silent_background_settle?(state, silent?),
        else: false

    blocked_by_repair? = repair? and not silent_settle?
    cards = Replies.card_count(state)
    people = people_of(Replies.ledger_open(state))
    silenced = if silent?, do: silenced_entries(people, named), else: []

    count =
      if terminal === "blocked",
        do: cards,
        else: cards + length(people) - length(fully_declined(named, silenced))

    waiting = Replies.ledger_waiting(state)

    body =
      cond do
        terminal === nil ->
          nil

        blocked_by_repair? ->
          %{
            "status" => "not_settled",
            "reason" => "repair_required",
            "guidance" => @repair_guidance
          }

        count > 0 ->
          %{
            "status" => "not_settled",
            "reason" => "provider_reply_required",
            "pending_count" => count,
            "waiting" => waiting,
            "guidance" => @waiting_guidance
          }

        terminal === "blocked" and people != [] ->
          %{
            "status" => "accepted",
            "outcome" => terminal,
            "notice" =>
              "Each person still waiting gets a runtime notice that this request could not be completed."
          }

        true ->
          %{"status" => "accepted", "outcome" => terminal}
      end

    {body, if(blocked_by_repair?, do: [], else: [:draft_clear])}
  end

  def finish_output(state, {leading, assistant, hwm, phase, terminal, unsettled}) do
    session_id = Data.field(state, :session_id)
    idle = %{"type" => "status", "session_id" => session_id, "status" => "idle"}
    base = Data.as_list(leading) ++ [assistant]

    result = fn events, outcome, effects, onboarding? ->
      {:ok, events, [{:hwm, hwm}],
       %{outcome: outcome, effects: effects, onboarding?: onboarding?}}
    end

    silent? = terminal === :silent or match?({:silent, _}, terminal)

    cond do
      not required?(phase) ->
        named =
          case terminal do
            {_, ids} -> Data.wrap(ids)
            _ -> []
          end

        cards = Replies.card_count(state)
        open_list = Replies.ledger_open(state)
        people = people_of(open_list)
        silenced = if silent?, do: silenced_entries(people, named), else: []
        declined = declined_events(session_id, named, silenced)

        if terminal === :blocked and people != [] and cards == 0 do
          result.(base ++ [blocked_fact(session_id, hwm), idle], :dispose, [], false)
        else
          pending =
            if terminal === :blocked,
              do: cards,
              else: cards + length(people) - length(fully_declined(named, silenced))

          rejected? = Data.truthy?(terminal) and pending > 0
          settled? = Data.truthy?(terminal) and not rejected?

          settlement =
            if settled?,
              do: %{"type" => "ack", "session_id" => session_id, "last_ack_message_id" => hwm},
              else: unsettled

          effects = if rejected?, do: [{:report, :provider_reply_obligation_rejection}], else: []
          outcome = if settled?, do: :completed, else: :check_progress
          result.(base ++ declined ++ [settlement, idle], outcome, effects, not settled?)
        end

      silent_background_settle?(state, silent?) ->
        ack = %{"type" => "ack", "session_id" => session_id, "last_ack_message_id" => hwm}
        events = base ++ transition_events(:completed, session_id, hwm) ++ [ack, idle]
        result.(events, :completed, [], false)

      true ->
        decision = policy({:no_tool_transition, phase})
        exhausted? = match?({:exhausted, _}, decision)
        {extra, bg_quiet?} = repair_transition(state, decision, session_id, hwm)
        events = base ++ extra ++ if(exhausted?, do: [], else: [idle])

        effects =
          cond do
            exhausted? and not bg_quiet? ->
              [
                {:report, "repair_failed"},
                {:activity, :llm_failed},
                {:activity, :idle}
              ]

            exhausted? ->
              [{:activity, :idle}]

            true ->
              []
          end

        result.(events, if(exhausted?, do: :final, else: :round_boundary), effects, false)
    end
  end

  def finish_output(_state, _args), do: Effect.fail(:function_clause)

  def output_committed(state, {plan, onboarding}) do
    outcome = Map.get(plan, :outcome)

    next_outcome =
      cond do
        Data.truthy?(onboarding) ->
          :completed

        outcome === :check_progress ->
          if StateQuery.model_guard_exhausted?(state), do: :park, else: :round_boundary

        true ->
          outcome
      end

    {next_outcome, Map.get(plan, :effects)}
  end

  def output_committed(_state, _args), do: Effect.fail(:function_clause)

  def finish_tool_batch(state, {events, hwm, wait, checkpoint, results_raw}) do
    results = Data.as_list(results_raw)

    decision =
      if Data.truthy?(checkpoint),
        do: checkpoint,
        else: transition(ReplyQuery.phase(state), results)

    session_id = Data.field(state, :session_id)
    {extra_repair, _} = repair_transition(state, decision, session_id, hwm)
    all_events = Data.as_list(events) ++ extra_repair
    idle = %{"type" => "status", "session_id" => session_id, "status" => "idle"}

    extra =
      cond do
        contained_failure?(results) ->
          [%{"type" => "ack", "session_id" => session_id, "last_ack_message_id" => hwm}, idle]

        Data.truthy?(wait) ->
          [idle]

        true ->
          []
      end

    {:ok, all_events ++ extra, hwm}
  end

  def finish_tool_batch(_state, _args), do: Effect.fail(:function_clause)

  def tool_continuation(_state, {park, terminal, async, wait, results, checkpoint}) do
    exhausted? = match?({:exhausted, _}, checkpoint)
    contained? = contained_failure?(Data.as_list(results))

    cond do
      Data.truthy?(park) -> :park
      Data.truthy?(terminal) -> :terminal_reply
      contained? -> :contained_failure
      exhausted? -> :repair_exhausted
      Data.truthy?(async) -> :async_pause
      Data.truthy?(wait) -> :wait
      true -> :round_boundary
    end
  end

  def tool_continuation(_state, _args), do: Effect.fail(:function_clause)

  def table do
    [
      {"presentation_policy", fn _, args -> policy(args) end},
      {"async_completion_events", &async_completion/2},
      {"recovered_completion_events", &recovered_completion/2},
      {"output_preparation", &output_preparation/2},
      {"output_committed", &output_committed/2},
      {"finish_output", &finish_output/2},
      {"finish_tool_batch", &finish_tool_batch/2},
      {"tool_batch_checkpoint",
       fn state, results -> transition(ReplyQuery.phase(state), Data.as_list(results)) end},
      {"tool_continuation", &tool_continuation/2}
    ]
  end
end
