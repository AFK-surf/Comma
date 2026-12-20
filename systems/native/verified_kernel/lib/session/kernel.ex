defmodule SalixVerifiedKernel.Session.Kernel do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{
    Activity,
    Async,
    Data,
    Effect,
    Fact,
    History,
    Metadata,
    Progress,
    Queue,
    Replies,
    Schema,
    Transcript,
    TranscriptCore
  }

  def inner(state, event) do
    kind = Data.get_in_map(event, "type")

    cond do
      kind === "async_tool_call_progress" ->
        Progress.progress_step(state, event)

      kind === "async_tool_call_started" ->
        Async.async_start(state, event)

      kind === "async_tool_call_completed" ->
        Async.async_terminal(state, event, "completed")

      kind === "async_tool_call_failed" ->
        Async.async_terminal(state, event, "failed")

      kind === "async_tool_call_cancelled" ->
        Async.async_terminal(state, event, "cancelled")

      kind === "capability_request_sync" ->
        Async.capability_sync(state, event)

      kind === "status" ->
        Metadata.status_transition(state, event)

      kind === "activity_status" ->
        Metadata.activity_transition(state, event)

      kind === "session_created" ->
        Metadata.metadata_created(state, event)

      kind === "conversation_source_advance" ->
        Metadata.conversation_source_advance(state, event)

      kind === "miniskills_selected" ->
        Data.write!(state, [{:miniskills, Data.get_in_map(event, "selection")}])

      kind === "session_system_prompt" ->
        Metadata.metadata_prompt(state, event)

      kind === "session_update" ->
        Metadata.metadata_update(state, event)

      kind === "compaction_failure" ->
        Metadata.compaction_failure(state, event)

      kind === "compaction_recovery" ->
        Metadata.compaction_recovery(state, event)

      kind === "queue_append" ->
        Queue.queue_append(state, event)

      kind === "queue_ack" ->
        Queue.queue_ack(state, event)

      kind === "queue_consume" and is_map(event) and Map.has_key?(event, "queue_id") ->
        Queue.queue_consume(state, event)

      kind === "visible_reply_repair" ->
        Replies.reply_repair(state, event)

      kind === "visible_reply_intent" ->
        Replies.reply_intent(state, event)

      kind in ["visible_reply_committed", "visible_reply_aborted"] ->
        Replies.retire_intent(state, event)

      kind === "visible_reply_activation_started" and is_map(event) and
          Map.has_key?(event, "scope") ->
        Replies.activation_started(state, Data.get_in_map(event, "scope"))

      kind === "visible_reply_activation_finished" and is_map(event) and
          Map.has_key?(event, "response_identity") ->
        Replies.activation_finished(state, Data.get_in_map(event, "response_identity"))

      kind === "provider_reply_obligation_resolved" ->
        key = Replies.resolved_key(state, event)
        Replies.obligation_resolve(state, key, event)

      kind === "provider_card_obligation_added" and is_map(event) and
        Map.has_key?(event, "conversation_id") and Map.has_key?(event, "limit") ->
        Replies.obligation_card(
          state,
          Data.get_in_map(event, "conversation_id"),
          Data.get_in_map(event, "limit")
        )

      kind === "ack" ->
        Replies.session_ack(state, event)

      kind === "wait_set" ->
        Data.write!(state, [{:wait, Data.event(event, "wait")}])

      kind === "wait_clear" ->
        Replies.wait_clear(state, event)

      kind === "tool_result" ->
        Transcript.transcript_tool_result(state, event)

      kind === "assistant" ->
        Transcript.transcript_assistant(state, event)

      kind === "session_log_message" ->
        Transcript.transcript_log(state, event)

      kind === "transcript_seed" ->
        Transcript.transcript_seed(state, event)

      kind === "runtime_message" ->
        Transcript.transcript_runtime(state, event)

      kind === "delivery" ->
        Transcript.transcript_delivery(state, event)

      kind === "session_event" ->
        Fact.session_event(state, event)

      kind === "compaction" ->
        History.history_compaction(state, event, false)

      kind === "provider_compaction" ->
        History.history_compaction(state, event, true)

      kind === "handover" ->
        History.history_handover(state, event)

      kind === "session_compact_result" ->
        History.compact_result(state, event)

      kind === "archive_advance" ->
        History.archive_advance(state, event)

      kind === "tool_result_stored" ->
        History.stored_result(state, event)

      kind === "session_stamp" ->
        Metadata.session_stamp(state, event)

      kind === "bump_hwm" ->
        TranscriptCore.bump_hwm_event(state, event)

      true ->
        state
    end
  end

  def prepare(state, raw_event) do
    if not Schema.admissible?(state, true) or not Schema.admissible?(raw_event) do
      Effect.fail(:schema, [
        "Session accepts pure ETF data, the State envelope, and MapSet data only"
      ])
    end

    if Data.get_in_map(state, :__struct__) !== SalixAgent.InternalSession.State or
         not is_map(raw_event) do
      Effect.fail(:function_clause)
    end

    event = Data.shallow_stringify(raw_event)
    target = Data.get_in_map(event, "session_id")

    if is_binary(target) and is_map(state) and Map.has_key?(state, :session_id) and
         not Data.numeric_eq?(target, Data.get_in_map(state, :session_id)) do
      {state, nil}
    else
      {inner(state, event), event}
    end
  end

  def prepare_trusted(state, raw_event) do
    if not Schema.admissible?(raw_event) do
      Effect.fail(:schema, [
        "Session accepts pure ETF data, the State envelope, and MapSet data only"
      ])
    end

    if Data.get_in_map(state, :__struct__) !== SalixAgent.InternalSession.State or
         not is_map(raw_event) do
      Effect.fail(:function_clause)
    end

    event = Data.shallow_stringify(raw_event)
    target = Data.get_in_map(event, "session_id")

    if is_binary(target) and is_map(state) and Map.has_key?(state, :session_id) and
         not Data.numeric_eq?(target, Data.get_in_map(state, :session_id)) do
      {state, nil}
    else
      {inner(state, event), event}
    end
  end

  defp raised(reason), do: {:raised, reason}

  defp schema_error do
    raised({:schema, ["continuations and observations must contain Session data"]})
  end

  @base_activity_fields [
    :status,
    :activity_status,
    :activity_status_updated_at,
    :wait,
    :next_message_id,
    :last_ack_message_id,
    :storage_format,
    :llm_failure_streak,
    :runaway_unsettled_streak,
    :repeated_tool_result_streak,
    :input_round_streak,
    :visible_reply_repair,
    :runtime_failure_reply,
    :messages
  ]

  @event_timestamp_fields [
    "created_at",
    "updated_at",
    "activity_status_updated_at",
    "status_updated_at"
  ]

  def activity_view(state) do
    format = Data.get_in_map(state, :storage_format)

    fields =
      if is_integer(format) and format >= 2 do
        @base_activity_fields
      else
        [:events | @base_activity_fields]
      end

    Enum.reduce(fields, %{}, fn name, acc ->
      if is_map(state) and Map.has_key?(state, name) do
        Map.put(acc, name, Map.get(state, name))
      else
        acc
      end
    end)
  end

  defp restore_activity(resident, view) do
    next = Data.put(resident, :activity_status, Data.get_in_map(view, :activity_status))

    next =
      if is_map(view) and Map.has_key?(view, :activity_status_updated_at) do
        Data.put(next, :activity_status_updated_at, Map.get(view, :activity_status_updated_at))
      else
        next
      end

    {:done, next}
  end

  defp activity_token(resident, state, next, event, observations) do
    {:activity, resident, state, next, event, observations}
  end

  def run_activity(state, next, event, observations) do
    case Effect.run_raw(observations, fn -> Activity.after_event(state, next, event) end) do
      {:ok, result, []} ->
        {:done, result}

      {:ok, _, _rest} ->
        raised({:invalid_observation, []})

      {:observe, request, _remaining} ->
        {:observe, request,
         activity_token(
           next,
           activity_view(state),
           activity_view(next),
           Data.select(event, @event_timestamp_fields),
           observations
         )}

      {:raised, reason} ->
        raised(reason)
    end
  end

  def run(state, event, observations \\ []) do
    if not Schema.admissible?(observations) do
      schema_error()
    else
      case Effect.run_raw(observations, fn -> prepare(state, event) end) do
        {:ok, {next, nil}, []} ->
          {:done, next}

        {:ok, {_, nil}, _rest} ->
          raised({:invalid_observation, []})

        {:ok, {next, normalized}, rest} ->
          run_activity(state, next, normalized, rest)

        {:observe, request, _remaining} ->
          {:observe, request, {:reduce, state, event, observations}}

        {:raised, reason} ->
          raised(reason)
      end
    end
  end

  def run_activity_trusted(state, next, event, observations) do
    case Effect.run_raw(observations, fn -> Activity.after_event(state, next, event) end) do
      {:ok, result, rest} ->
        if Effect.settled?(rest) do
          {:done, result}
        else
          raised({:invalid_observation, []})
        end

      {:observe, request, _remaining} ->
        {:observe, request,
         activity_token(
           next,
           activity_view(state),
           activity_view(next),
           Data.select(event, @event_timestamp_fields),
           observations
         )}

      {:raised, reason} ->
        raised(reason)
    end
  end

  def run_trusted(state, event, observations \\ []) do
    if not Schema.admissible?(observations) do
      schema_error()
    else
      case Effect.run_raw(observations, fn -> prepare_trusted(state, event) end) do
        {:ok, {next, nil}, rest} ->
          if Effect.settled?(rest) do
            {:done, next}
          else
            raised({:invalid_observation, []})
          end

        {:ok, {next, normalized}, rest} ->
          run_activity_trusted(state, next, normalized, rest)

        {:observe, request, _remaining} ->
          {:observe, request, {:reduce, state, event, observations}}

        {:raised, reason} ->
          raised(reason)
      end
    end
  end

  def resume(token, observation) do
    if not Schema.admissible?(observation) do
      schema_error()
    else
      case token do
        {:reduce, state, event, observations} when is_list(observations) ->
          run(state, event, observations ++ [observation])

        {:activity, resident, state, next, event, observations} when is_list(observations) ->
          if Schema.admissible?(state) and Schema.admissible?(next) and
               Schema.admissible?(event) and Schema.admissible?(observations) do
            observations = observations ++ [observation]

            case Effect.run_raw(observations, fn -> Activity.after_event(state, next, event) end) do
              {:ok, view, []} ->
                restore_activity(resident, view)

              {:ok, _, _rest} ->
                raised({:invalid_observation, []})

              {:observe, request, _remaining} ->
                {:observe, request, activity_token(resident, state, next, event, observations)}

              {:raised, reason} ->
                raised(reason)
            end
          else
            schema_error()
          end

        _ ->
          raised({:invalid_observation, []})
      end
    end
  end

  def resume_trusted(token, observation) do
    if not Schema.admissible?(observation) do
      schema_error()
    else
      case token do
        {:reduce, state, event, observations} when is_list(observations) ->
          run_trusted(state, event, observations ++ [observation])

        {:activity, resident, state, next, event, observations} when is_list(observations) ->
          observations = observations ++ [observation]

          case Effect.run_raw(observations, fn -> Activity.after_event(state, next, event) end) do
            {:ok, view, rest} ->
              if Effect.settled?(rest) do
                restore_activity(resident, view)
              else
                raised({:invalid_observation, []})
              end

            {:observe, request, _remaining} ->
              {:observe, request, activity_token(resident, state, next, event, observations)}

            {:raised, reason} ->
              raised(reason)
          end

        _ ->
          raised({:invalid_observation, []})
      end
    end
  end

  def detach({:done, next}), do: {next, {:done}}

  def detach({:observe, request, {:reduce, state, event, observations}}),
    do: {state, {:observe, request, {:reduce, event, observations}}}

  def detach({:observe, request, {:activity, next, state, view, event, observations}}),
    do: {next, {:observe, request, {:activity, state, view, event, observations}}}

  def detach({:observe, request, {:op, kind, state, name, args, observations}}),
    do: {state, {:observe, request, {:op, kind, name, args, observations}}}

  def detach(other), do: {nil, other}

  def attach(resident, {:reduce, event, observations}),
    do: {:reduce, resident, event, observations}

  def attach(resident, {:activity, state, view, event, observations}),
    do: {:activity, resident, state, view, event, observations}

  def attach(resident, {:op, kind, name, args, observations}),
    do: {:op, kind, resident, name, args, observations}

  def attach(_resident, other), do: other
end
