defmodule SalixVerifiedKernel.Session.Query.Reply do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect, Fact, Json, Replies, TranscriptCore}

  # --- Field readers ---

  def sv(value, key, fallback \\ nil) do
    if is_map(value) do
      cond do
        Map.has_key?(value, key) -> Map.get(value, key)
        Data.has_atom_key?(value, key) -> Data.get_atom_key(value, key)
        true -> fallback
      end
    else
      fallback
    end
  end

  def sv_key(value, key, fallback) do
    if is_map(value) do
      cond do
        Map.has_key?(value, key) ->
          Map.get(value, key)

        is_binary(key) and String.valid?(key) ->
          try do
            atom = String.to_existing_atom(key)
            if Map.has_key?(value, atom), do: Map.get(value, atom), else: fallback
          rescue
            ArgumentError -> fallback
          end

        true ->
          fallback
      end
    else
      fallback
    end
  end

  def policy_value(value, key) when is_map(value) do
    Data.default(Map.get(value, key), Data.get_atom_key(value, key))
  end

  def policy_value(_value, _key), do: nil

  def non_neg_int(n) when is_integer(n) and n >= 0, do: n
  def non_neg_int(_), do: 0

  def present_binary?(value), do: is_binary(value) and value != ""
  def present_term(value), do: if(present_binary?(value), do: value, else: nil)

  defp trimmed(raw) when is_binary(raw), do: Data.trim(raw)
  defp trimmed(value), do: value

  # --- SalixAgent.VisibleReplyPolicy ---

  def phase(state) do
    repair = Map.get(state, :visible_reply_repair)

    if is_map(repair) do
      if Data.string_chars!(policy_value(repair, "status")) === "required" do
        {:repair_required, non_neg_int(policy_value(repair, "attempts"))}
      else
        :clean
      end
    else
      :clean
    end
  end

  def guard(state) do
    repair = Map.get(state, :visible_reply_repair)

    if is_map(repair) do
      status = Data.string_chars!(policy_value(repair, "status"))

      tagged = fn name ->
        {
          name,
          non_neg_int(policy_value(repair, "attempts")),
          non_neg_int(policy_value(repair, "revision")),
          non_neg_int(policy_value(repair, "diagnostic_hwm"))
        }
      end

      cond do
        status === "required" -> tagged.(:repair_required)
        status === "exhausted" -> tagged.(:repair_exhausted)
        true -> :clean
      end
    else
      :clean
    end
  end

  def target_tool(call) do
    name = Data.string_chars!(policy_value(call, "name"))
    args = Data.default(policy_value(call, "args"), %{})

    if name === "call" and is_map(args) do
      trimmed(Data.string_chars!(policy_value(args, "tool")))
    else
      trimmed(name)
    end
  end

  # --- SalixAgent.VisibleReplyScope ---

  def source_ids(messages) do
    messages
    |> Enum.flat_map(fn message ->
      value = sv(message, "source_message_id")
      if present_binary?(value), do: [value], else: []
    end)
    |> Data.uniq()
  end

  def trusted_origin_matches?(origin, common) do
    is_map(origin) and is_map(common) and
      sv(origin, "provider") === "internal" and
      sv(origin, "conversation_kind") === "user_chat" and
      sv(origin, "source_actor_type") === "user" and
      sv(origin, "agent_group_id") === sv(common, "agent_group_id") and
      sv(origin, "conversation_id") === sv(common, "conversation_id") and
      sv(origin, "participant_id") === sv(common, "participant_id")
  end

  def trusted_source_entries(messages), do: trusted_entries_loop(messages, [], nil)

  defp trusted_entries_loop([], _entries, nil), do: nil
  defp trusted_entries_loop([], [], _common), do: nil
  defp trusted_entries_loop([], entries, common), do: {:ok, Enum.reverse(entries), common}

  defp trusted_entries_loop([message | rest], entries, common) do
    source_id = sv(message, "source_message_id")
    origin = sv(message, "trusted_origin")
    conversation = sv(origin, "conversation_id")
    message_id = sv(origin, "message_id")
    participant = sv(origin, "participant_id")
    group = sv(origin, "agent_group_id")

    if present_binary?(source_id) and is_map(origin) and
         sv(origin, "provider") === "internal" and
         sv(origin, "conversation_kind") === "user_chat" and
         sv(origin, "source_actor_type") === "user" and
         present_binary?(conversation) and present_binary?(message_id) and
         present_binary?(participant) and present_binary?(group) do
      next = %{
        conversation_id: conversation,
        participant_id: participant,
        agent_group_id: group
      }

      entry = %{"source_message_id" => source_id, "message_id" => message_id}

      case common do
        nil -> trusted_entries_loop(rest, [entry | entries], next)
        ^next -> trusted_entries_loop(rest, [entry | entries], common)
        _ -> nil
      end
    else
      nil
    end
  end

  def decode_args(args) when is_map(args), do: args

  def decode_args(raw) when is_binary(raw) do
    case Json.decode(raw) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> %{}
    end
  end

  def decode_args(_), do: %{}

  def canonical_source_send_call?(call, conversation) do
    if target_tool(call) !== "im_api.internal.send_message" do
      false
    else
      args = decode_args(sv(call, "args", %{}))
      params = if sv(call, "name") === "call", do: sv(args, "params", %{}), else: args
      sv(params, "conversation_id") === conversation
    end
  end

  def source_send_call?(call, conversation) do
    is_map(call) and canonical_source_send_call?(call, conversation)
  end

  def explicit_source_send_intent?(messages, conversation) do
    Enum.any?(messages, fn message ->
      Data.enum_until(sv(message, "tool_calls", []), false, fn _acc, call ->
        if source_send_call?(call, conversation), do: {false, true}, else: {true, false}
      end)
    end)
  end

  def executed_nested_source_send?(state, common, sources) do
    group = sv(common, "agent_group_id")
    conversation = sv(common, "conversation_id")

    if is_binary(group) and is_binary(conversation) and is_list(sources) do
      key = Fact.egress_key(group, conversation, sources)
      payload = sv_key(sv(state, "visible_reply_egress_facts", %{}), key, %{})

      sv(payload, "agent_group_id") === group and
        sv(payload, "conversation_id") === conversation and
        sv(payload, "source_message_ids", []) === sources and
        sv(payload, "ownership_key") === key
    else
      Effect.fail(:function_clause)
    end
  end

  def source_send_owns_reply?(state, messages, common, sources) do
    explicit_source_send_intent?(messages, sv(common, "conversation_id")) or
      executed_nested_source_send?(state, common, sources)
  end

  def trusted_async_continuation?(message, messages, sources, common) do
    tool_call_id = sv(message, "source_tool_call_id")
    kind = sv(message, "type")
    inherited = Data.wrap(sv(message, "trusted_origin_source_message_ids", []))
    allowed = Data.wrap(sources)

    kind in ["tool_call_completed", "tool_call_failed"] and
      present_binary?(tool_call_id) and
      inherited != [] and
      Enum.all?(inherited, &(&1 in allowed)) and
      trusted_origin_matches?(sv(message, "trusted_origin"), common) and
      Enum.any?(messages, fn candidate ->
        sv(candidate, "role") === "tool" and
          sv(candidate, "tool_call_id") === tool_call_id and
          sv(candidate, "status") === "async_running"
      end)
  end

  def only_trusted_async_continuations?(messages, sources, common) do
    messages
    |> Enum.filter(fn message ->
      sv(message, "role") === "runtime" and sv(message, "no_wake") !== true
    end)
    |> Enum.all?(&trusted_async_continuation?(&1, messages, sources, common))
  end

  def persisted_compacted_scope(state, messages, sources) do
    scope = sv(state, "visible_reply_activation_scope")
    ack = sv(state, "last_ack_message_id", 0)
    compacted_through = sv(state, "compacted_through", 0)
    scope_ids = sv(scope, "source_message_ids", [])

    scoped_messages? =
      Enum.all?(messages, fn message ->
        role = sv(message, "role")
        no_wake = sv(message, "no_wake")

        cond do
          role === "user" ->
            no_wake === true

          role === "runtime" and no_wake !== true ->
            inherited = Data.wrap(sv(message, "trusted_origin_source_message_ids", []))
            allowed = Data.wrap(scope_ids)

            inherited != [] and
              Enum.all?(inherited, &(&1 in allowed)) and
              trusted_origin_matches?(sv(message, "trusted_origin"), scope)

          true ->
            true
        end
      end)

    cond do
      phase(state) !== :clean -> :none
      not Replies.valid_scope?(scope) -> :none
      sources !== scope_ids -> :none
      not Data.greater?(compacted_through, ack) -> :none
      not scoped_messages? -> :none
      source_send_owns_reply?(state, messages, scope, scope_ids) -> :none
      true -> {:ok, scope}
    end
  end

  defp derive_scope(state, sources, current, user_messages, compacted_scope, compacted_ids) do
    compacted_ids_list = Data.wrap(compacted_ids)
    merged_ids = Data.uniq(compacted_ids_list ++ source_ids(user_messages))

    with true <- phase(state) === :clean,
         true <- user_messages != [],
         true <- merged_ids === sources,
         true <- sources != [],
         {:ok, entries, common} <- trusted_source_entries(user_messages),
         true <-
           compacted_ids_list == [] or trusted_origin_matches?(compacted_scope, common),
         true <- only_trusted_async_continuations?(current, sources, common),
         false <- source_send_owns_reply?(state, current, common, sources) do
      inherited = Data.as_list(sv(compacted_scope, "source_messages", []))

      {reused, fresh} =
        Enum.split_with(entries, fn entry ->
          sv(entry, "source_message_id") in compacted_ids_list
        end)

      if Enum.all?(reused, &(&1 in inherited)) do
        {:ok,
         %{
           "version" => 1,
           "provider" => "internal",
           "agent_group_id" => Map.get(common, :agent_group_id),
           "conversation_id" => Map.get(common, :conversation_id),
           "conversation_kind" => "user_chat",
           "participant_id" => Map.get(common, :participant_id),
           "source_actor_type" => "user",
           "source_message_ids" => sources,
           "source_messages" => inherited ++ fresh
         }}
      else
        nil
      end
    else
      _ -> nil
    end
  end

  def derive(state, sources) when is_map(state) and is_list(sources) do
    last_ack = Data.default(sv(state, "last_ack_message_id"), 0)

    reversed =
      Data.enum_fold(sv(state, "messages", []), [], fn acc, message ->
        id = Data.default(sv(message, "id"), 0)
        if is_integer(id) and Data.greater?(id, last_ack), do: [message | acc], else: acc
      end)

    ids = Data.wrap(sources)

    current =
      reversed
      |> Enum.reverse()
      |> Enum.filter(fn message ->
        role = sv(message, "role")

        cond do
          role === "user" ->
            sv(message, "source_message_id") in ids or
              (sv(message, "no_wake") === true and
                 not present_binary?(sv(message, "source_message_id")))

          role === "runtime" ->
            inherited = Data.wrap(sv(message, "trusted_origin_source_message_ids", []))
            inherited == [] or Enum.any?(inherited, &(&1 in ids))

          true ->
            true
        end
      end)

    user_messages =
      Enum.filter(current, fn message ->
        sv(message, "role") === "user" and
          (sv(message, "no_wake") !== true or present_binary?(sv(message, "source_message_id")))
      end)

    stored = sv(state, "visible_reply_activation_scope", %{})
    past? = Data.greater?(sv(state, "compacted_through", 0), last_ack)
    compacted_scope = if past? and Replies.valid_scope?(stored), do: stored, else: %{}
    compacted_ids = sv(compacted_scope, "source_message_ids", [])

    case derive_scope(state, sources, current, user_messages, compacted_scope, compacted_ids) do
      {:ok, _} = result -> result
      nil -> persisted_compacted_scope(state, current, sources)
    end
  end

  def derive(_state, _sources), do: :none

  def current_source_message_ids(state) when is_map(state) do
    last_ack = sv(state, "last_ack_message_id", 0)

    selected =
      Data.enum_fold(sv(state, "messages", []), [], fn acc, message ->
        id = sv(message, "id", 0)

        if sv(message, "role") === "user" and is_integer(id) and Data.greater?(id, last_ack),
          do: [message | acc],
          else: acc
      end)
      |> Enum.reverse()

    ids = source_ids(selected)
    scope = sv(state, "visible_reply_activation_scope")

    if Data.greater?(sv(state, "compacted_through", 0), last_ack) and
         Replies.valid_scope?(scope) do
      Data.uniq(Data.as_list(sv(scope, "source_message_ids")) ++ ids)
    else
      ids
    end
  end

  def current_source_message_ids(_state), do: []

  def comma_sources(state) do
    all = current_source_message_ids(state)
    last_ack = sv(state, "last_ack_message_id", 0)

    comma =
      Data.enum_fold(sv(state, "messages", []), [], fn acc, message ->
        origin = sv(message, "trusted_origin")

        if sv(message, "role") === "user" and
             Data.greater?(sv(message, "id", 0), last_ack) and
             sv(origin, "provider") === "internal" and
             sv(origin, "conversation_kind") === "user_chat" and
             sv(origin, "source_actor_type") === "user" do
          [message | acc]
        else
          acc
        end
      end)
      |> Enum.reverse()

    others? =
      Data.enum_fold(sv(state, "messages", []), false, fn found, message ->
        origin = sv(message, "trusted_origin")
        actor = sv(origin, "source_actor_type")

        found or
          (sv(message, "role") === "user" and sv(message, "no_wake") !== true and
             Data.greater?(sv(message, "id", 0), last_ack) and
             actor in ["provider_user", "user"] and
             sv(origin, "provider") !== "internal")
      end)

    conversations =
      comma
      |> Enum.map(fn message -> sv(sv(message, "trusted_origin"), "conversation_id") end)
      |> Data.uniq()

    passive =
      Data.enum_fold(sv(state, "messages", []), [], fn acc, message ->
        id = sv(message, "id", 0)
        src = sv(message, "source_message_id")

        if sv(message, "role") === "user" and sv(message, "no_wake") === true and
             is_integer(id) and Data.greater?(id, last_ack) and present_binary?(src),
           do: [src | acc],
           else: acc
      end)

    active_all =
      if Enum.any?(all, &(&1 not in passive)),
        do: Enum.reject(all, &(&1 in passive)),
        else: all

    ids = source_ids(comma)
    if others? and length(conversations) == 1 and ids != [], do: ids, else: active_all
  end

  def activation_candidate(state), do: derive(state, comma_sources(state))

  def scopes_equivalent?({left, right}) when is_map(left) and is_map(right) do
    drop = fn value ->
      value |> Data.remove("response_identity") |> Data.remove(:response_identity)
    end

    Data.numeric_eq?(drop.(left), drop.(right))
  end

  def scopes_equivalent?(_args), do: false

  # --- Actor reply plans ---

  def reusable_scope(state, candidate) do
    current = Data.field(state, :visible_reply_activation_scope)

    if Replies.valid_scope?(current) and scopes_equivalent?({current, candidate}) do
      {:ok, current}
    else
      :none
    end
  end

  def activation_start(state, {minted, session_id, now}) do
    case reusable_scope(state, minted) do
      {:ok, current} ->
        {:ok, [], [], %{scope: current}}

      _ ->
        case activation_candidate(state) do
          {:ok, candidate} when is_map(candidate) ->
            if scopes_equivalent?({candidate, minted}) do
              current = Data.field(state, :visible_reply_activation_scope)

              event = %{
                "type" => "visible_reply_activation_started",
                "session_id" => session_id,
                "scope" => minted,
                "created_at" => now
              }

              {:ok, [event], [],
               %{
                 scope: minted,
                 replaced_scope: if(Replies.valid_scope?(current), do: current, else: nil)
               }}
            else
              {:error, :visible_reply_scope_changed}
            end

          _ ->
            {:error, :visible_reply_scope_changed}
        end
    end
  end

  def activation_start(_state, _args), do: Effect.fail(:function_clause)

  def activation_retirement(state, {session_id, now}) do
    scope = Data.field(state, :visible_reply_activation_scope)

    if Replies.valid_scope?(scope) do
      event = %{
        "type" => "visible_reply_activation_finished",
        "session_id" => session_id,
        "response_identity" => policy_value(scope, "response_identity"),
        "created_at" => now
      }

      {[event], %{scope: nil, retired_scope: scope}}
    else
      {[], %{scope: nil}}
    end
  end

  def activation_retirement(_state, _args), do: Effect.fail(:function_clause)

  def abort_pending_reply(state, {session_id, now}) do
    intent = Data.field(state, :visible_reply_intent)

    if is_map(intent) do
      hwm = Data.default(policy_value(intent, "assistant_message_id"), 0)

      events = [
        %{
          "type" => "visible_reply_aborted",
          "session_id" => session_id,
          "idempotency_key" => policy_value(intent, "idempotency_key"),
          "created_at" => now
        },
        %{"type" => "ack", "session_id" => session_id, "last_ack_message_id" => hwm},
        %{"type" => "status", "session_id" => session_id, "status" => "idle"}
      ]

      {:ok, events, hwm, intent}
    else
      :none
    end
  end

  def abort_pending_reply(_state, _args), do: Effect.fail(:function_clause)

  # --- SalixAgent.ProviderReplyObligation ---

  def obligation_key_of(target) when is_map(target) do
    parts =
      if Replies.obligation_value(target, "kind") === "task_card" do
        [
          Replies.obligation_value(target, "provider"),
          "task_card",
          Replies.obligation_value(target, "conversation_id")
        ]
      else
        [
          Replies.obligation_value(target, "provider"),
          Replies.obligation_value(target, "connect_id"),
          Replies.obligation_value(target, "channel"),
          Replies.obligation_value(target, "thread_ts")
        ]
      end

    case Json.encode(parts) do
      bytes when is_binary(bytes) -> bytes |> Data.sha256() |> Data.hex()
      nil -> Effect.fail(:invalid_term)
    end
  end

  def obligation_key_of(_target), do: Effect.fail(:function_clause)

  def pending_obligations(state) do
    state
    |> Replies.obligation_map()
    |> Data.entries()
    |> Enum.map(&elem(&1, 1))
    |> Data.sorted_by(&Map.get(&1, "key"))
  end

  def pending_obligation_count(state), do: length(Data.entries(Replies.obligation_map(state)))
  def blocking_obligation_count(state), do: length(Data.entries(Replies.obligation_map(state)))

  def admission_full?(state, {payload, limit})
      when is_map(state) and is_map(payload) and is_integer(limit) and limit >= 0 do
    accepted =
      Data.uniq(
        Enum.map(Data.entries(Replies.obligation_map(state)), &elem(&1, 0)) ++
          Replies.queued_obligations(state)
      )

    target =
      Replies.normalize_obligation(Replies.obligation_value(payload, "provider_reply_obligation"))

    if is_map(target) and Map.has_key?(target, "key") do
      key = Map.get(target, "key")
      key not in accepted and length(accepted) >= Data.integer_value(limit)
    else
      false
    end
  end

  def admission_full?(_state, _args), do: false

  def external_ack_events(state, hwm) when is_integer(hwm) do
    sid = Data.field(state, :session_id)
    messages = Data.wrap(Data.default(Replies.obligation_value(state, "messages"), []))

    taken? = fn source ->
      Enum.any?(messages, fn message ->
        Replies.obligation_value(message, "role") === "user" and
          Replies.obligation_value(message, "source_message_id") === source and
          case Replies.obligation_value(message, "id") do
            id when is_integer(id) -> id <= Data.integer_value(hwm)
            _ -> false
          end
      end)
    end

    state
    |> Replies.obligation_map()
    |> Data.entries()
    |> Enum.map(&elem(&1, 1))
    |> Enum.reject(&(Replies.obligation_value(&1, "kind") === "task_card"))
    |> Enum.flat_map(fn entry ->
      ids =
        entry
        |> Replies.obligation_value("source_message_ids")
        |> Data.wrap()
        |> Enum.filter(taken?)

      if ids == [] do
        []
      else
        [
          %{
            "type" => "provider_reply_obligation_resolved",
            "session_id" => sid,
            "obligation_key" => Map.get(entry, "key"),
            "outcome" => "external_runtime",
            "source_message_ids" => ids
          }
        ]
      end
    end)
  end

  def external_ack_events(_state, _hwm), do: []

  def send_resolves(state, {operation, params}) when is_map(state) and is_binary(operation) do
    event = Replies.egress_event(nil, operation, params, nil, nil)
    if is_map(event), do: Replies.resolved_key(state, event), else: nil
  end

  def send_resolves(_state, _args), do: nil

  def provider_egress_event(_state, {session_id, operation, params, result, call_id}),
    do: Replies.egress_event(session_id, operation, params, result, call_id)

  def provider_egress_event(_state, {session_id, operation, params, result, call_id, round}),
    do: Replies.egress_event(session_id, operation, params, result, call_id, round)

  def provider_egress_event(_state, _args), do: nil

  def source_entry_of(_state, {origin, source}) when is_map(origin) and is_binary(source) do
    Replies.source_entry(%{}, %{
      "role" => "user",
      "trusted_origin" => origin,
      "source_message_id" => source
    })
  end

  def source_entry_of(_state, _args), do: nil

  def egress_answers_of(_state, {entry, egress}) when is_map(entry) and is_map(egress),
    do: Replies.egress_answers?(entry, egress)

  def egress_answers_of(_state, _args), do: false

  # --- SalixAgent.Round and SalixAgent.ContextProviders ---

  def prompt_snapshot(state, args) do
    prompt = present_term(args)
    stored = present_term(Map.get(state, :system_prompt))

    if prompt === nil or prompt === stored do
      {[], stored}
    else
      {[
         %{
           "type" => "session_system_prompt",
           "session_id" => Data.field(state, :session_id),
           "system_prompt" => prompt
         }
       ], prompt}
    end
  end

  def provider_states_of(state) do
    TranscriptCore.provider_states(
      Data.default(
        Map.get(state, :context_provider_states),
        Map.get(state, "context_provider_states")
      )
    )
  end

  def table do
    [
      {"visible_reply_phase", fn state, _ -> phase(state) end},
      {"visible_reply_guard", fn state, _ -> guard(state) end},
      {"derive_visible_reply_scope", &derive/2},
      {"current_source_message_ids", fn state, _ -> current_source_message_ids(state) end},
      {"valid_activation_scope?", fn _, args -> Replies.valid_scope?(args) end},
      {"scopes_equivalent?", fn _, args -> scopes_equivalent?(args) end},
      {"pending_obligations", fn state, _ -> pending_obligations(state) end},
      {"pending_obligation_count", fn state, _ -> pending_obligation_count(state) end},
      {"blocking_obligation_count", fn state, _ -> blocking_obligation_count(state) end},
      {"obligation_admission_full?", &admission_full?/2},
      {"send_resolves", &send_resolves/2},
      {"provider_egress_event", &provider_egress_event/2},
      {"source_entry", &source_entry_of/2},
      {"egress_answers?", &egress_answers_of/2},
      {"external_ack_events", &external_ack_events/2},
      {"normalize_obligation", fn _, args -> Replies.normalize_obligation(args) end},
      {"obligation_key", fn _, args -> obligation_key_of(args) end},
      {"prepare_prompt_snapshot", &prompt_snapshot/2},
      {"provider_states", fn state, _ -> provider_states_of(state) end}
    ]
  end
end
