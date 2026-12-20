defmodule SalixVerifiedKernel.Session.HandoverHost do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{
    Activity,
    Data,
    Effect,
    HandoverPolicy,
    Inspect,
    Presentation,
    TranscriptCore
  }

  alias SalixVerifiedKernel.Session.Query.{
    Compaction,
    Materialize,
    Round,
    State
  }

  @default_window 128_000
  @reason_max_bytes 2048
  @truncation_suffix "...[truncated]"
  @recent_limit 5
  @long_chat 20

  defp seconds, do: div(Data.integer_value(Effect.observe(:time)), 1000)

  defp utf8_prefix(_raw, 0), do: <<>>

  defp utf8_prefix(raw, n) do
    part = binary_part(raw, 0, n)
    if String.valid?(part), do: part, else: utf8_prefix(raw, n - 1)
  end

  def truncate_reason(raw) when is_binary(raw) do
    if byte_size(raw) <= @reason_max_bytes do
      raw
    else
      utf8_prefix(raw, @reason_max_bytes - byte_size(@truncation_suffix)) <> @truncation_suffix
    end
  end

  def reason_text(reason) when is_binary(reason) do
    if String.valid?(reason) do
      truncate_reason(reason)
    else
      truncate_reason(Inspect.render(reason, 50, @reason_max_bytes))
    end
  end

  def reason_text(reason) when is_atom(reason), do: truncate_reason(Atom.to_string(reason))

  def reason_text(other), do: truncate_reason(Inspect.render(other, 20, @reason_max_bytes))

  def result(status, reason \\ nil) do
    if reason === nil do
      %{"status" => status}
    else
      %{"reason" => reason_text(reason), "status" => status}
    end
  end

  def result_events(session_id, res, source) when is_binary(source) and source != "" do
    reason = Map.get(res, "reason")

    base = %{
      "type" => "session_compact_result",
      "session_id" => session_id,
      "source_message_id" => source,
      "status" => Map.get(res, "status"),
      "created_at" => seconds()
    }

    [if(reason === nil, do: base, else: Map.put(base, "reason", reason))]
  end

  def result_events(_session_id, _res, _source), do: []

  def window(config) when is_map(config) do
    case Map.get(config, "context_tokens") do
      n when is_integer(n) and n > 0 -> n
      _ -> @default_window
    end
  end

  def window(_config), do: @default_window

  defp pick(value, key) when is_map(value) do
    if Map.has_key?(value, key) do
      Map.get(value, key)
    else
      Data.get_atom_key(value, key)
    end
  end

  defp pick(_value, _key), do: nil

  defp nat_of(n) when is_integer(n) and n >= 0, do: n
  defp nat_of(_), do: nil

  defp text_of(raw) when is_binary(raw) do
    if String.valid?(raw) and raw != "", do: raw, else: nil
  end

  defp text_of(atom) when is_atom(atom) and atom != nil do
    name = Atom.to_string(atom)
    if name == "", do: nil, else: name
  end

  defp text_of(_), do: nil

  defp bool_of(true), do: true
  defp bool_of(false), do: false
  defp bool_of(_), do: nil

  def last_call(state) do
    messages = state |> Data.field(:messages) |> Data.wrap() |> Enum.reverse()

    found =
      Materialize.find_first(
        fn message ->
          if State.pick(message, "role") != "assistant" do
            false
          else
            tokens = State.pick(message, "input_tokens")
            is_integer(tokens) and tokens > 0
          end
        end,
        messages
      )

    if found === nil do
      nil
    else
      %{
        generation: nat_of(State.pick(found, "request_summary_sequence")) || 0,
        at_ms: (nat_of(State.pick(found, "created_at")) || 0) * 1000,
        tokens: nat_of(State.pick(found, "input_tokens")) || 0,
        profile: text_of(State.pick(found, "profile_id")),
        model: text_of(State.pick(found, "model")),
        protocol: text_of(State.pick(found, "protocol"))
      }
    end
  end

  def overflow_pending?(state) do
    marker = Data.field(state, :context_overflow_recovery)

    if not is_map(marker) or
         not (Map.has_key?(marker, "transcript_hwm") and
                Map.has_key?(marker, "summary_sequence") and
                Map.has_key?(marker, "compacted_through")) do
      false
    else
      if Activity.terminal_failure?(state) or State.failures_exhausted?(state) do
        false
      else
        hwm = Data.sub(Data.default(Data.field(state, :next_message_id), 0), 1)

        Data.numeric_eq?(Map.get(marker, "transcript_hwm"), hwm) and
          Data.numeric_eq?(
            Map.get(marker, "summary_sequence"),
            Data.field(state, :summary_sequence)
          ) and
          Data.numeric_eq?(
            Map.get(marker, "compacted_through"),
            Data.field(state, :compacted_through)
          )
      end
    end
  end

  def policy_state(state) do
    generation = nat_of(Data.field(state, :summary_sequence)) || 0

    if State.repair_required?(state) do
      %{generation: generation, last: nil, overflow: false}
    else
      %{
        generation: generation,
        last: last_call(state),
        overflow: overflow_pending?(state)
      }
    end
  end

  def cache_facts(generation, facts, manual) do
    touch =
      case nat_of(pick(facts, "cache_touch_generation")) do
        ^generation -> nat_of(pick(facts, "cache_touch_ms"))
        _ -> nil
      end

    enabled =
      case bool_of(pick(facts, "cold_enabled")) do
        nil -> true
        value -> value
      end

    %{
      now_ms: nat_of(pick(facts, "now_ms")) || 0,
      ttl_ms: nat_of(pick(facts, "cache_ttl_ms")),
      touch_ms: touch,
      cost: nat_of(pick(facts, "reread_cost_micros")),
      threshold: nat_of(pick(facts, "cold_threshold_micros")),
      override: bool_of(pick(facts, "cold_override")),
      enabled: enabled,
      window:
        nat_of(window(%{"context_tokens" => pick(facts, "context_tokens")})) || @default_window,
      cap: nat_of(pick(facts, "context_cap")),
      profile: text_of(pick(facts, "profile_id")),
      model: text_of(pick(facts, "model")),
      protocol: text_of(pick(facts, "protocol")),
      manual: manual,
      evictable_tokens: nat_of(pick(facts, "evictable_tokens")),
      marginal_min_tokens: nat_of(pick(facts, "marginal_min_tokens")),
      keep_cost_micros: nat_of(pick(facts, "keep_cost_micros")),
      handover_cost_micros: nat_of(pick(facts, "handover_cost_micros"))
    }
  end

  def reason_for(state, facts, manual) do
    ps = policy_state(state)
    HandoverPolicy.trigger(ps, cache_facts(ps.generation, facts, manual))
  end

  def required?(state, facts), do: reason_for(state, facts, nil) != nil

  def handover_start_id(state, messages, include_no_wake \\ true) do
    fresh_start =
      if include_no_wake do
        Compaction.fresh_user_input_start_id(state, messages)
      else
        Compaction.fresh_wakeable_input_start_id(state, messages)
      end

    candidates =
      [
        fresh_start,
        State.pending_assistant_id(state),
        Compaction.tool_continuation_start_id(state, messages)
      ]
      |> Enum.reject(&is_nil/1)

    case candidates do
      [] -> nil
      [first | rest] -> Enum.reduce(rest, first, &Data.minimum(&2, &1))
    end
  end

  def drop_unfinished(state, messages, include_no_wake \\ true) do
    start = handover_start_id(state, messages, include_no_wake)

    if start === nil do
      messages
    else
      Enum.take_while(messages, fn message ->
        Data.greater?(start, Compaction.compaction_message_id(message))
      end)
    end
  end

  defp sanitize(messages), do: Data.as_list(Presentation.sanitize_context(messages))

  def fenced_live(state), do: sanitize(Data.as_list(Compaction.live_messages(state)))

  def compactable_live(state, include_no_wake \\ true) do
    live = Data.as_list(Compaction.live_messages(state))
    sanitize(drop_unfinished(state, live, include_no_wake))
  end

  defp matches_observed_generation?(state, found) do
    sequence = State.pick(found, "request_summary_sequence")
    watermark = State.pick(found, "request_compacted_through")
    current_sequence = Data.default(Data.field(state, :summary_sequence), 0)
    current_watermark = Data.default(Data.field(state, :compacted_through), 0)

    (is_integer(sequence) and is_integer(watermark) and
       Data.numeric_eq?(sequence, current_sequence) and
       Data.numeric_eq?(watermark, current_watermark)) or
      (is_nil(sequence) and is_nil(watermark) and
         Data.numeric_eq?(current_sequence, 0) and
         Data.numeric_eq?(current_watermark, 0))
  end

  def boundary_from_full(state, full, include_no_wake \\ true) do
    live = compactable_live(state, include_no_wake)
    groups = Compaction.tool_closed_groups(full)

    ends =
      Enum.reduce(groups, MapSet.new(), fn grp, acc ->
        case List.last(grp) do
          nil -> acc
          last -> MapSet.put(acc, Data.integer_value(Compaction.compaction_message_id(last)))
        end
      end)

    Enum.reduce(live, nil, fn message, found ->
      id = Compaction.compaction_message_id(message)

      if is_integer(id) and MapSet.member?(ends, id), do: id, else: found
    end)
  end

  def boundary(state, include_no_wake \\ true) do
    boundary_from_full(state, fenced_live(state), include_no_wake)
  end

  defp is_user?(message), do: Compaction.both(message, "role") == "user"

  def recent_conversations(messages) do
    messages
    |> Enum.reverse()
    |> Enum.reduce_while({[], []}, fn message, {seen, out} ->
      cond do
        length(out) >= @recent_limit ->
          {:halt, {seen, out}}

        not is_user?(message) ->
          {:cont, {seen, out}}

        true ->
          id = pick(Compaction.both(message, "trusted_origin"), "conversation_id")

          if is_binary(id) and id != "" and id not in seen do
            {:cont, {[id | seen], [%{"id" => id} | out]}}
          else
            {:cont, {seen, out}}
          end
      end
    end)
    |> elem(1)
    |> Enum.reverse()
  end

  def pending_sources(messages, start, ack_floor, through) do
    next =
      Enum.find(messages, fn message ->
        id = Data.integer_value(Compaction.compaction_message_id(message))
        role = Compaction.both(message, "role")

        id > through and role != "summary" and
          not (role == "user" and Compaction.both(message, "no_wake") === true)
      end)

    case next do
      nil ->
        []

      message ->
        if is_user?(message) do
          []
        else
          floor = if Compaction.both(message, "role") == "runtime", do: ack_floor, else: start

          messages
          |> Enum.reverse()
          |> Enum.reduce_while([], fn msg, out ->
            id = Data.integer_value(Compaction.compaction_message_id(msg))

            cond do
              id > through ->
                {:cont, out}

              id <= floor ->
                {:halt, out}

              is_user?(msg) ->
                seq = Compaction.both(msg, "seq")
                entry = if is_integer(seq), do: seq, else: Compaction.compaction_message_id(msg)
                {:cont, [entry | out]}

              out != [] ->
                {:halt, out}

              true ->
                {:cont, out}
            end
          end)
        end
    end
  end

  def active_async_tools(state) do
    calls = Data.field(state, :async_tool_calls)

    if not is_map(calls) do
      []
    else
      calls
      |> Data.entries()
      |> Enum.flat_map(fn {key, record} ->
        status = pick(record, "status")

        if status == "running" or status === :running do
          [%{"id" => key, "name" => pick(record, "tool_name")}]
        else
          []
        end
      end)
    end
  end

  def handover_event(state, reason, clear?, through) do
    sid = Data.field(state, :session_id)
    generation = Data.add(Data.default(Data.field(state, :summary_sequence), 0), 1)
    covered = State.covered_seq(state, through)
    previous = Map.get(state, :handover)
    before = Data.integer_value(Data.default(Data.field(state, :compacted_through), 0))

    ack_floor =
      max(before, Data.integer_value(Data.default(Data.field(state, :last_ack_message_id), 0)))

    cut = Data.integer_value(through)
    messages = Data.wrap(Data.default(Data.field(state, :messages), []))

    earlier =
      if is_map(previous), do: Data.integer_value(pick(previous, "user_message_count")), else: 0

    users =
      Enum.count(messages, fn message ->
        id = Data.integer_value(Compaction.compaction_message_id(message))
        is_user?(message) and id > before and id <= cut
      end)

    count = earlier + users
    wait = Data.field(state, :wait)

    wait_facts =
      if is_map(wait) do
        Data.select(Data.stringify(wait), ["reason", "wait_id", "deadline_ms"])
      else
        nil
      end

    tools = active_async_tools(state)

    preamble = %{
      "generation" => generation,
      "reason" => HandoverPolicy.reason_name(reason),
      "mode" => if(clear?, do: "clear", else: "afresh"),
      "handover_through" => through,
      "previous_seq_through" => covered,
      "user_message_count" => count,
      "long_chat" => count > @long_chat,
      "pending_source_message_ids" => pending_sources(messages, before, ack_floor, cut),
      "recent_conversations" => recent_conversations(messages),
      "active_async_tools" => tools,
      "wait" => wait_facts
    }

    %{
      "type" => "handover",
      "session_id" => sid,
      "summary_sequence" => generation,
      "compacted_through" => through,
      "compacted_seq" => covered,
      "handover" => preamble,
      "created_at" => seconds()
    }
  end

  defp last_id(state, []), do: Data.field(state, :compacted_through)

  defp last_id(_state, live) do
    [first | rest] = Enum.map(live, fn message -> Map.get(message, :id) end)
    Enum.reduce(rest, first, &Data.maximum(&2, &1))
  end

  def prepare(state, {mode, facts}) do
    manual =
      cond do
        mode === :handover or mode === :compact -> :afresh
        mode === :clear -> :clear
        true -> nil
      end

    source = pick(facts, "source_message_id")
    sid = Data.field(state, :session_id)

    done = fn status, reason ->
      outcome = result(status, reason)
      {:done, outcome, result_events(sid, outcome, source)}
    end

    default_include_no_wake = manual != :clear
    live = compactable_live(state, default_include_no_wake)
    admitted = Compaction.admission(state, {manual != nil, last_id(state, live)})

    {admitted, include_no_wake} =
      if admitted === :no_new_live_messages and default_include_no_wake and
           reason_for(state, facts, manual) === :overflow do
        overflow_live = compactable_live(state, false)

        next_admitted =
          Compaction.admission(state, {manual != nil, last_id(state, overflow_live)})

        if next_admitted === :ok, do: {next_admitted, false}, else: {next_admitted, true}
      else
        {admitted, default_include_no_wake}
      end

    if admitted !== :ok do
      done.("noop", admitted)
    else
      case reason_for(state, facts, manual) do
        nil ->
          done.("noop", :below_threshold)

        reason ->
          watermark = Data.default(Data.field(state, :compacted_through), 0)
          through_opt = boundary(state, include_no_wake)

          through_opt =
            if reason === :overflow and include_no_wake and
                 (through_opt === nil or Data.at_most?(through_opt, watermark)) do
              boundary(state, false)
            else
              through_opt
            end

          cond do
            through_opt === nil ->
              done.("noop", :no_tool_closed_boundary)

            Data.at_most?(through_opt, watermark) ->
              done.("noop", :no_new_live_messages)

            true ->
              event = handover_event(state, reason, manual === :clear, through_opt)
              outcome = result("handed_over", HandoverPolicy.reason_name(reason))
              {:done, outcome, [event | result_events(sid, outcome, source)]}
          end
      end
    end
  end

  def prepare(_state, _args), do: Effect.fail(:function_clause)

  def external_prepare(state, {keep_t, over_t}) do
    keep = nat_of(keep_t)
    over = nat_of(over_t)
    if is_nil(keep) or is_nil(over), do: Effect.fail(:function_clause)

    if Data.field(state, :status) === :active do
      []
    else
      last_ack = Data.integer_value(Data.default(Data.field(state, :last_ack_message_id), 0))
      full = fenced_live(state)

      acked =
        Enum.filter(full, fn message ->
          id = Compaction.compaction_message_id(message)
          is_integer(id) and id <= last_ack
        end)

      if length(acked) <= max(over, keep) do
        []
      else
        cut_msg = Enum.at(acked, length(acked) - keep - 1)
        cut = Data.integer_value(Compaction.compaction_message_id(cut_msg))
        groups = Compaction.tool_closed_groups(full)

        ends =
          Enum.reduce(groups, MapSet.new(), fn grp, acc ->
            case List.last(grp) do
              nil -> acc
              last -> MapSet.put(acc, Data.integer_value(Compaction.compaction_message_id(last)))
            end
          end)

        through =
          Enum.reduce(acked, nil, fn message, found ->
            id = Compaction.compaction_message_id(message)

            if Data.integer_value(id) <= cut and MapSet.member?(ends, Data.integer_value(id)) do
              id
            else
              found
            end
          end)

        cond do
          through === nil ->
            []

          Data.at_most?(through, Data.default(Data.field(state, :compacted_through), 0)) ->
            []

          true ->
            [handover_event(state, :external, false, through)]
        end
      end
    end
  end

  def external_prepare(_state, _args), do: Effect.fail(:function_clause)

  def settled_result_events(state, {status, reason, source}) do
    status_str =
      cond do
        is_binary(status) and String.valid?(status) -> status
        is_atom(status) -> Atom.to_string(status)
        true -> ""
      end

    value = result(status_str, reason)
    {value, result_events(Data.field(state, :session_id), value, source)}
  end

  def settled_result_events(_state, _args), do: Effect.fail(:function_clause)

  defp preview(v) do
    raw = if is_binary(v), do: v, else: Inspect.render(v)
    if byte_size(raw) <= 4096, do: raw, else: utf8_prefix(raw, 4096)
  end

  def overflow_failure(reason) do
    %{
      "type" => "llm_error",
      "provider" => "runtime",
      "category" => "context_overflow",
      "message" =>
        "Context remains too large after recovery. Reduce the current input, tool output, or fixed prompt.",
      "retryable" => false,
      "details" => preview(reason)
    }
  end

  def activation_plan(state, {prompt, facts}) do
    %{
      "compact" => required?(state, facts),
      "args" => {[], nil, prompt, true},
      "sequential" => Round.guard_disposition_pending?(state)
    }
  end

  def activation_plan(_state, _args), do: Effect.fail(:function_clause)

  def reason_query(state, facts) do
    case reason_for(state, facts, nil) do
      nil -> nil
      reason -> HandoverPolicy.reason_name(reason)
    end
  end

  def last_call_query(state) do
    case last_call(state) do
      nil -> nil
      c -> %{"generation" => c.generation, "at_ms" => c.at_ms, "tokens" => c.tokens}
    end
  end

  def observed_call_query(state, facts) do
    generation = nat_of(Data.field(state, :summary_sequence)) || 0
    messages = state |> Data.field(:messages) |> Data.wrap() |> Enum.reverse()

    found =
      Materialize.find_first(
        fn message ->
          if State.pick(message, "role") != "assistant" do
            false
          else
            tokens = State.pick(message, "input_tokens")
            is_integer(tokens) and tokens > 0
          end
        end,
        messages
      )

    if found === nil or not matches_observed_generation?(state, found) do
      %{"tokens" => 0, "expired" => false, "generation" => generation}
    else
      tokens = nat_of(State.pick(found, "input_tokens")) || 0
      created_at = nat_of(State.pick(found, "created_at")) || 0

      expired =
        if State.repair_required?(state) do
          false
        else
          call = %{
            generation: generation,
            at_ms: created_at * 1000,
            tokens: tokens,
            profile: nil,
            model: nil,
            protocol: nil
          }

          HandoverPolicy.expired?(cache_facts(generation, facts, nil), call)
        end

      %{"tokens" => tokens, "expired" => expired, "generation" => generation}
    end
  end

  def marginal_window_query(state) do
    zero = %{
      "has_boundary" => false,
      "kept_observed_tokens" => 0,
      "new_evictable_tokens" => 0,
      "new_kept_tokens" => 0
    }

    messages = state |> Data.field(:messages) |> Data.wrap() |> Enum.reverse()

    found =
      Materialize.find_first(
        fn message ->
          if State.pick(message, "role") != "assistant" do
            false
          else
            tokens = State.pick(message, "input_tokens")
            is_integer(tokens) and tokens > 0
          end
        end,
        messages
      )

    if found === nil or not matches_observed_generation?(state, found) do
      zero
    else
      lcid = Data.integer_value(Compaction.compaction_message_id(found))

      compacted_through =
        Data.integer_value(Data.default(Data.field(state, :compacted_through), 0))

      full = fenced_live(state)
      through_opt = boundary_from_full(state, full)
      has_boundary = through_opt != nil and Data.integer_value(through_opt) > compacted_through

      through =
        if through_opt != nil, do: Data.integer_value(through_opt), else: compacted_through

      {kept_observed_bytes, new_evictable_bytes, new_kept_bytes} =
        Enum.reduce(full, {0, 0, 0}, fn msg, {ko, ne, nk} ->
          bytes = TranscriptCore.message_bytes(msg)
          b = if is_integer(bytes) and bytes > 0, do: bytes, else: 0
          msg_id = Data.integer_value(Compaction.compaction_message_id(msg))

          if msg_id < lcid do
            if not has_boundary or msg_id > through, do: {ko + b, ne, nk}, else: {ko, ne, nk}
          else
            if has_boundary and msg_id <= through, do: {ko, ne + b, nk}, else: {ko, ne, nk + b}
          end
        end)

      %{
        "has_boundary" => has_boundary,
        "kept_observed_tokens" => div(max(0, kept_observed_bytes), 4),
        "new_evictable_tokens" => div(max(0, new_evictable_bytes), 4),
        "new_kept_tokens" => div(max(0, new_kept_bytes), 4)
      }
    end
  end

  def table do
    [
      {"compaction_required?", &required?/2},
      {"handover_reason", &reason_query/2},
      {"handover_observed_call", &observed_call_query/2},
      {"handover_marginal_window", fn state, _args -> marginal_window_query(state) end},
      {"last_model_call", fn state, _args -> last_call_query(state) end},
      {"activation_plan", &activation_plan/2},
      {"context_overflow_pending?", fn state, _args -> overflow_pending?(state) end},
      {"compaction_window", fn _state, config -> window(config) end},
      {"compaction_prepare", &prepare/2},
      {"external_handover", &external_prepare/2},
      {"compaction_result_events", &settled_result_events/2},
      {"context_overflow_failure", fn _state, reason -> overflow_failure(reason) end}
    ]
  end
end
