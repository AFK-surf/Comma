defmodule SalixVerifiedKernel.Session.Settlement do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{
    Activity,
    Async,
    Command,
    Data,
    Effect,
    Presentation,
    Replies
  }

  alias SalixVerifiedKernel.Session.Query.Materialize
  alias SalixVerifiedKernel.Session.Query.Reply, as: ReplyQuery
  alias SalixVerifiedKernel.Session.Query.Round, as: RoundQuery
  alias SalixVerifiedKernel.Session.Query.State, as: StateQuery

  def ready?(state) do
    ReplyQuery.blocking_obligation_count(state) == 0 and
      not StateQuery.pending_visible_reply?(state) and
      Materialize.materialize(state, 100) == {[], false, 0}
  end

  defp successful?(result) do
    RoundQuery.value_of(result, "error") !== true and
      RoundQuery.value_of(result, "status") not in [
        "async_running",
        "running",
        "failed",
        "error",
        "guidance"
      ]
  end

  defp valid_binding?(binding) when is_map(binding) do
    id = Map.get(binding, "assistant_id")
    ack = Map.get(binding, "last_ack_message_id")
    call = Map.get(binding, "tool_call_id")

    is_integer(id) and is_integer(ack) and id > ack and
      is_binary(call) and call != "" and
      Map.get(binding, "outcome") in ["done", "blocked"]
  end

  defp valid_binding?(_binding), do: false

  def wake?(id, event) when is_map(event) do
    payload = Map.get(event, "payload")

    Map.get(event, "type") === "queue_append" and is_map(payload) and
      Map.get(payload, "source_tool_call_id") === id
  end

  def wake?(_id, _event), do: false

  def without_wake(events, id), do: Enum.reject(events, &wake?(id, &1))

  def notice(sid, wake, id) do
    item = Data.put(wake, "wake", false)
    payload = Data.stringify(Data.default(Data.access!(item, "payload"), %{}))
    Materialize.runtime_event(sid, item, payload, id)
  end

  def notices(sid, start, wakes) do
    wakes
    |> Enum.with_index()
    |> Enum.map(fn {wake, k} -> notice(sid, wake, Data.add(start, k)) end)
  end

  def settled?(events) do
    Enum.any?(events, fn event ->
      is_map(event) and
        Map.get(event, "kind") in [
          "terminal_reply_delivered",
          "channel_onboarding_settled",
          "runtime_failure_reply_settled"
        ]
    end)
  end

  defp completed_repair(sid) do
    %{"type" => "visible_reply_repair", "session_id" => sid, "status" => "completed"}
  end

  defp terminal_events(sid, hwm, kind, details) do
    [
      %{
        "type" => "session_event",
        "session_id" => sid,
        "kind" => kind,
        "event" => Map.put(details, "settled_ack_hwm", hwm)
      },
      %{"type" => "wait_clear", "session_id" => sid},
      %{"type" => "ack", "session_id" => sid, "last_ack_message_id" => hwm},
      %{"type" => "status", "session_id" => sid, "status" => "idle"}
    ]
  end

  defp text(value) do
    case Data.string_chars!(value) do
      raw when is_binary(raw) -> if String.valid?(raw), do: raw, else: ""
      _ -> ""
    end
  end

  def resolved_as(sid, key, outcome) do
    %{
      "type" => "provider_reply_obligation_resolved",
      "session_id" => sid,
      "obligation_key" => key,
      "outcome" => outcome
    }
  end

  def left_events(sid, open_list, outcome) do
    Enum.map(open_list, fn entry ->
      res_outcome = if Map.get(entry, "kind") === "task_card", do: "abandoned", else: outcome
      resolved_as(sid, Map.get(entry, "key"), res_outcome)
    end)
  end

  def abandon_events(sid, intent, repair) do
    a =
      if is_map(intent) do
        [
          %{
            "type" => "visible_reply_aborted",
            "session_id" => sid,
            "idempotency_key" => Replies.obligation_value(intent, "idempotency_key")
          }
        ]
      else
        []
      end

    b =
      if is_map(repair) do
        [%{"type" => "visible_reply_repair", "session_id" => sid, "status" => "aborted"}]
      else
        []
      end

    a ++ b
  end

  def guard_local_settlement(state) do
    if not RoundQuery.guard_disposition_pending?(state) do
      nil
    else
      reason = RoundQuery.failure_reason(state)
      people = RoundQuery.ledger_people(state)

      if Enum.any?(people, &(Data.wrap(Map.get(&1, "targets")) != [])) do
        nil
      else
        runaway? = reason === "runaway"

        if not runaway? and StateQuery.pending_visible_reply?(state) do
          nil
        else
          hwm = Data.sub(Data.field(state, :next_message_id), 1)
          sources = RoundQuery.current_source_ids(state)

          details = %{
            "failure_reason" => reason,
            "context_source_message_ids" => sources,
            "source_message_ids" => sources,
            "consecutive_unsettled_rounds" => Activity.unsettled_count(state),
            "unreachable" => Enum.map(people, &Map.get(&1, "key")),
            "notification_outcome" => "unavailable",
            "notification_reason" => "no_destination",
            "outcome" => "blocked"
          }

          sid = Data.field(state, :session_id)
          open_list = Replies.ledger_open(state)
          intent = Data.field(state, :visible_reply_intent)
          repair = Data.field(state, :visible_reply_repair)
          abandon = if runaway?, do: abandon_events(sid, intent, repair), else: []
          kind = if runaway?, do: "runtime_runaway_retired", else: "runtime_failure_disposed"

          left_events(sid, open_list, "unreachable") ++
            abandon ++ terminal_events(sid, hwm, kind, details)
        end
      end
    end
  end

  def terminal(state, record, result, events) do
    binding = RoundQuery.value_of(record, "terminal_reply")
    onboarding? = is_map(binding) and Map.get(binding, "kind") === "channel_onboarding"

    terminal_ok? =
      successful?(result) or
        (onboarding? and
           RoundQuery.value_of(result, "status") in ["guidance", "error", "failed", "completed"])

    if not (valid_binding?(binding) and terminal_ok? and
              RoundQuery.binding_matches?(state, binding)) do
      nil
    else
      sid = Data.field(state, :session_id)
      call = Map.get(binding, "tool_call_id")
      wakes = Enum.filter(events, &wake?(call, &1))
      kept = without_wake(events, call) ++ if(onboarding?, do: [completed_repair(sid)], else: [])
      start = Data.field(Command.project(state, kept), :next_message_id)
      next_events = kept ++ notices(sid, start, wakes)
      next = Command.project(state, next_events)

      if not (RoundQuery.binding_matches?(next, binding) and
                ReplyQuery.phase(next) === :clean and
                ready?(next) and
                not RoundQuery.reply_running?(next)) do
        nil
      else
        hwm = Data.sub(Data.field(next, :next_message_id), 1)

        outcome =
          if onboarding? and not successful?(result),
            do: "blocked",
            else: Map.get(binding, "outcome")

        details = Map.put(binding, "outcome", outcome)
        kind = if onboarding?, do: "channel_onboarding_settled", else: "terminal_reply_delivered"
        next_events ++ terminal_events(sid, hwm, kind, details)
      end
    end
  end

  def onboarding(state, results, events, router?) do
    scope = RoundQuery.onboarding_scope(state)

    if not is_map(scope) or not router? do
      nil
    else
      source = RoundQuery.onboarding_source_message_id(state, Map.get(scope, "source_message_id"))

      if not is_integer(source) do
        nil
      else
        next = Command.project(state, events)
        next_id = Data.field(next, :next_message_id)

        exhausted? =
          StateQuery.model_guard_exhausted?(next) or
            Data.integer_value(next_id) - source >= 24 or
            RoundQuery.onboarding_send_completed?(next, Data.field(state, :last_ack_message_id)) or
            Enum.any?(results, fn result ->
              RoundQuery.value_of(result, "name") in RoundQuery.onboarding_send_tools() and
                RoundQuery.value_of(result, "status") not in ["running", "async_running"]
            end)

        if not exhausted? or RoundQuery.onboarding_scope(next) != scope or
             not ready?(next) or RoundQuery.reply_running?(next) do
          nil
        else
          sid = Data.field(state, :session_id)

          details = %{
            "source_message_id" => Map.get(scope, "source_message_id"),
            "context_source_message_ids" => Map.get(scope, "context_source_message_ids"),
            "outcome" => "blocked"
          }

          events ++
            [completed_repair(sid)] ++
            terminal_events(sid, Data.sub(next_id, 1), "channel_onboarding_settled", details)
        end
      end
    end
  end

  def prepare_events(sid, unreachable, attempt) do
    Enum.map(unreachable, &resolved_as(sid, &1, "unreachable")) ++
      [
        %{
          "type" => "session_event",
          "session_id" => sid,
          "kind" => "runtime_failure_reply_attempted",
          "source" => "internal_runtime",
          "event" => attempt
        }
      ]
  end

  def guard_prepare(state, aid) do
    if not RoundQuery.guard_disposition_pending?(state) do
      nil
    else
      people = RoundQuery.ledger_people(state)
      reachable = Enum.filter(people, &(Data.wrap(Map.get(&1, "targets")) != []))

      if reachable == [] do
        nil
      else
        sid = Data.field(state, :session_id)
        reason = RoundQuery.failure_reason(state)
        sid_text = text(sid)
        aid_text = text(aid)

        notice_entries =
          reachable
          |> Enum.with_index()
          |> Enum.map(fn {entry, k} ->
            target = entry |> Map.get("targets") |> Data.wrap() |> List.first()

            %{
              "key" => Map.get(entry, "key"),
              "reply_target" => target,
              "tool_call_id" => "runtime-failure-reply:#{sid_text}:#{aid_text}:#{k}"
            }
          end)

        unreachable =
          people
          |> Enum.filter(&(Data.wrap(Map.get(&1, "targets")) == []))
          |> Enum.map(&Map.get(&1, "key"))

        attempt = %{
          "kind" => "ledger",
          "agent_id" => Data.field(state, :agent_id),
          "session_id" => sid,
          "assistant_id" => aid,
          "last_ack_message_id" => Data.field(state, :last_ack_message_id),
          "context_source_message_ids" => RoundQuery.current_source_ids(state),
          "tool_call_id" => "runtime-failure-reply:#{sid_text}:#{aid_text}",
          "failure_reason" => reason,
          "billing_reason" => Activity.billing_failure_reason(state),
          "outcome" => "blocked",
          "notices" => notice_entries
        }

        %{"attempt" => attempt, "events" => prepare_events(sid, unreachable, attempt)}
      end
    end
  end

  def notice_ids(attempt) when is_map(attempt) do
    attempt |> Map.get("notices") |> Data.wrap() |> Enum.map(&Map.get(&1, "tool_call_id"))
  end

  def notice_ids(_attempt), do: []

  def completed_result(results, id) do
    case Enum.find(results, &(RoundQuery.value_of(&1, "id") === id)) do
      nil ->
        nil

      result ->
        if RoundQuery.value_of(result, "status") === "completed" and successful?(result),
          do: result,
          else: nil
    end
  end

  def cleanup_notices(sid, stale, results, now) do
    Enum.map(stale, fn id ->
      result = completed_result(results, id)

      %{
        "type" =>
          if(result !== nil, do: "async_tool_call_completed", else: "async_tool_call_failed"),
        "session_id" => sid,
        "tool_call_id" => id,
        "result" => result,
        "error_class" => "runtime_failure_notification_unknown",
        "completed_at" => now
      }
    end)
  end

  def cleanup_cancels(sid, targets, results, now) do
    Enum.map(targets, fn id ->
      result = completed_result(results, id)

      if result !== nil do
        %{
          "type" => "async_tool_call_completed",
          "session_id" => sid,
          "tool_call_id" => id,
          "result" => result,
          "completed_at" => now
        }
      else
        %{
          "type" => "async_tool_call_cancelled",
          "session_id" => sid,
          "tool_call_id" => id,
          "cancelled_at" => now,
          "cancel_reason" =>
            "Runtime guard ended this local execution; external completion and cleanup remain unconfirmed."
        }
      end
    end)
  end

  def guard_cleanup_events(state, {given, now}) do
    attempt = Data.field(state, :runtime_failure_reply)

    if not is_map(attempt) or not is_integer(now) do
      nil
    else
      sid = Data.field(state, :session_id)

      results =
        cond do
          is_list(given) -> Data.wrap(given)
          given === nil -> []
          true -> [given]
        end

      stale =
        attempt
        |> notice_ids()
        |> Enum.filter(fn id ->
          case Async.resolve_result(state, id) do
            {:ok, record} -> RoundQuery.value_of(record, "status") === "running"
            _ -> false
          end
        end)

      notice_evts = cleanup_notices(sid, stale, results, now)

      if Map.get(attempt, "failure_reason") !== "guard" do
        notice_evts
      else
        targets = RoundQuery.guard_cleanup_targets(state)
        notice_evts ++ cleanup_cancels(sid, Data.wrap(targets), results, now)
      end
    end
  end

  def guard_cleanup_events(_state, _args), do: Effect.fail(:function_clause)

  defp running?(result), do: RoundQuery.value_of(result, "status") in ["running", "async_running"]

  def guard_settlement(state, results, events) do
    binding = Data.field(state, :runtime_failure_reply)

    cond do
      not valid_binding?(binding) ->
        nil

      Map.get(binding, "agent_id") !== Data.field(state, :agent_id) ->
        nil

      Map.get(binding, "session_id") !== Data.field(state, :session_id) ->
        nil

      is_binary(Map.get(binding, "notification_outcome")) ->
        nil

      true ->
        ids = notice_ids(binding)

        if Enum.any?(results, &(RoundQuery.value_of(&1, "id") not in ids or running?(&1))) do
          nil
        else
          model? = Map.get(binding, "failure_reason") === "model"
          runaway? = Map.get(binding, "failure_reason") === "runaway"
          sid = Data.field(state, :session_id)
          next1 = Command.project(state, events)
          raw_calls = Data.default(Data.field(next1, :async_tool_calls), %{})
          calls = if is_map(raw_calls), do: raw_calls, else: %{}

          if Enum.any?(ids, fn id ->
               rec = Map.get(calls, id)
               is_map(rec) and Map.get(rec, "status") === "running"
             end) do
            nil
          else
            open_keys = Enum.map(Replies.ledger_open(next1), &Map.get(&1, "key"))

            noticed =
              binding |> Map.get("notices") |> Data.wrap() |> Enum.map(&Map.get(&1, "key"))

            undelivered = Enum.filter(noticed, &(&1 in open_keys))

            refused? =
              results != [] and
                Enum.all?(results, &(RoundQuery.value_of(&1, "status") === "guidance"))

            resolutions = Enum.map(undelivered, &resolved_as(sid, &1, "notified"))
            events2 = events ++ resolutions
            next2 = Command.project(state, events2)
            intent = Data.field(next2, :visible_reply_intent)
            repair = Data.field(next2, :visible_reply_repair)
            abandon = if runaway?, do: abandon_events(sid, intent, repair), else: []
            aid = Map.get(binding, "assistant_id")

            remaining =
              Enum.filter(Replies.ledger_open(next2), fn entry ->
                case Map.get(entry, "message_id") do
                  opened when is_integer(opened) -> opened <= Data.integer_value(aid)
                  _ -> true
                end
              end)

            left_list = if model?, do: Presentation.people_of(remaining), else: remaining
            left = left_events(sid, left_list, "unreachable")
            events3 = events2 ++ abandon ++ left
            next3 = Command.project(state, events3)
            owed? = Enum.any?(Replies.ledger_open(next3), &Replies.fences?(aid, &1))

            work_remains? =
              RoundQuery.reply_running?(next3) or owed? or
                StateQuery.pending_visible_reply?(next3)

            cond do
              not model? and work_remains? ->
                nil

              Data.integer_value(Data.field(next3, :last_ack_message_id)) >=
                  Data.integer_value(aid) ->
                events3

              true ->
                messages = StateQuery.proper_list(Data.default(Data.field(next3, :messages), []))

                later_inputs =
                  Enum.filter(messages, fn message ->
                    Data.integer_value(RoundQuery.value_of(message, "id")) >
                      Data.integer_value(aid) and
                      RoundQuery.value_of(message, "role") in ["user", "runtime", "assistant"] and
                      RoundQuery.value_of(message, "source_tool_call_id") not in ids
                  end)

                raw_tail = Data.integer_value(Data.field(next3, :next_message_id)) - 1

                tail =
                  if Data.integer_value(Data.field(next3, :compacted_through)) >
                       Data.integer_value(aid),
                     do: Data.integer_value(aid),
                     else: raw_tail

                hwm =
                  Enum.reduce(later_inputs, tail, fn message, high ->
                    min(high, Data.integer_value(RoundQuery.value_of(message, "id")) - 1)
                  end)

                if hwm < Data.integer_value(aid) do
                  nil
                else
                  notification =
                    cond do
                      undelivered == [] -> "delivered"
                      refused? -> "refused"
                      true -> "unknown"
                    end

                  details =
                    binding
                    |> Map.put("notification_outcome", notification)
                    |> Map.put("notification_hwm", hwm)
                    |> Map.put("undelivered", undelivered)
                    |> Map.put(
                      "outcome",
                      if(notification === "unknown", do: "failure_unknown", else: "blocked")
                    )
                    |> Map.put(
                      "public_summary",
                      "This request could not be completed. Any unconfirmed external effects still require cleanup."
                    )

                  repair_evt = %{
                    "type" => "visible_reply_repair",
                    "session_id" => sid,
                    "status" => "exhausted",
                    "diagnostic_hwm" => hwm
                  }

                  quiet_evts = Enum.reduce(ids, events3, fn id, acc -> without_wake(acc, id) end)

                  if model? do
                    receipt = %{
                      "type" => "session_event",
                      "session_id" => sid,
                      "kind" => "runtime_failure_reply_settled",
                      "event" => details
                    }

                    own_waits = Enum.filter(ids, &Replies.wait_exact?(next3, &1))

                    own_wait_evts =
                      Enum.map(own_waits, fn id ->
                        %{"type" => "wait_clear", "session_id" => sid, "tool_call_id" => id}
                      end)

                    if work_remains? do
                      quiet_evts ++
                        own_wait_evts ++
                        [receipt, %{"type" => "status", "session_id" => sid, "status" => "idle"}]
                    else
                      quiet_evts ++
                        terminal_events(sid, hwm, "runtime_failure_reply_settled", details)
                    end
                  else
                    kind =
                      if runaway?,
                        do: "runtime_runaway_retired",
                        else: "runtime_failure_reply_settled"

                    quiet_evts ++ [repair_evt] ++ terminal_events(sid, hwm, kind, details)
                  end
                end
            end
          end
        end
    end
  end

  def batch(state, {events_raw, results_raw, track, _unsettled, reset, router}) do
    events = Data.as_list(events_raw)
    results = Data.as_list(results_raw)

    guard =
      if Data.truthy?(track) and
           not Enum.all?(results, &(is_map(&1) and Map.get(&1, :status) === "guidance")) do
        [reset]
      else
        []
      end

    events = events ++ guard
    next = Command.project(state, events)

    parked? =
      (guard != [] and StateQuery.runaway_exhausted?(next)) or
        StateQuery.repeated_exhausted?(next) or
        StateQuery.round_budget_exhausted?(next)

    sid = Data.field(state, :session_id)

    events =
      events ++
        if(parked?,
          do: [%{"type" => "status", "session_id" => sid, "status" => "idle"}],
          else: []
        )

    events =
      case results do
        [result] ->
          case terminal(state, result, result, events) do
            nil -> Data.default(guard_settlement(state, [result], events), events)
            term_evts -> term_evts
          end

        [] ->
          events

        _ ->
          Data.default(guard_settlement(state, results, events), events)
      end

    if settled?(events) do
      events
    else
      Data.default(onboarding(state, results, events, Data.truthy?(router)), events)
    end
  end

  def batch(_state, _args), do: Effect.fail(:function_clause)

  def quiet?(state) do
    not StateQuery.pending_visible_reply?(state) and
      Materialize.materialize(state, 100) == {[], false, 0} and
      not RoundQuery.reply_running?(state)
  end

  defp telegram_entry(entry) do
    origin = Map.get(entry, "trusted_origin")

    if RoundQuery.text_key(origin, "provider") !== "telegram" do
      nil
    else
      destination = RoundQuery.text_key(origin, "provider_context")

      chat =
        if is_map(destination),
          do: Data.default(Map.get(destination, "chat_id"), Map.get(destination, "channel_id")),
          else: nil

      if is_map(destination) and Map.has_key?(destination, "connect_id") and chat !== nil do
        text_or_empty = fn v -> if v === nil, do: "", else: Data.string_chars!(v) end

        %{
          "obligation_key" => Map.get(entry, "key"),
          "source_message_ids" => Data.default(Map.get(entry, "source_message_ids"), []),
          "source_message_id" => RoundQuery.text_key(origin, "source_message_id"),
          "trusted_origin" => origin,
          "connect_id" => Map.get(destination, "connect_id"),
          "chat_id" => Data.string_chars!(chat),
          "message_thread_id" => text_or_empty.(Map.get(destination, "message_thread_id")),
          "reply_to_message_id" => text_or_empty.(Map.get(destination, "message_id"))
        }
      else
        nil
      end
    end
  end

  def reply_context(state, args) do
    key = fn k -> RoundQuery.text_key(args, k) end
    origin = key.("trusted_origin")
    router? = key.("role") === "router" and key.("router_authority") === true
    settle? = key.("call_count") === 1 and quiet?(state)

    common = %{
      "agent_id" => key.("agent_id"),
      "session_id" => Data.field(state, :session_id),
      "context_source_message_ids" => key.("source_message_ids"),
      "assistant_id" => key.("assistant_id"),
      "last_ack_message_id" => Data.field(state, :last_ack_message_id)
    }

    if router? do
      welcome = RoundQuery.onboarding_scope(state)

      welcome_ctx =
        if is_map(welcome) do
          w_origin = Map.get(welcome, "trusted_origin")
          destination = RoundQuery.text_key(w_origin, "provider_context")

          chat =
            if is_map(destination),
              do:
                Data.default(Map.get(destination, "chat_id"), Map.get(destination, "channel_id")),
              else: nil

          if is_map(destination) and chat !== nil do
            Map.merge(common, %{
              "kind" => "channel_onboarding",
              "connect_id" => Map.get(destination, "connect_id"),
              "chat_id" => Data.string_chars!(chat),
              "source_message_id" => Map.get(welcome, "source_message_id"),
              "trusted_origin" => w_origin,
              "eligible" => settle?
            })
          else
            nil
          end
        else
          nil
        end

      if welcome_ctx !== nil do
        welcome_ctx
      else
        people = RoundQuery.ledger_people(state)
        targets = Enum.flat_map(people, &Data.wrap(Map.get(&1, "targets")))
        telegram = people |> Enum.map(&telegram_entry/1) |> Enum.filter(&is_map/1)

        cond do
          targets != [] or telegram != [] ->
            Map.merge(common, %{
              "kind" => "ledger",
              "targets" => targets,
              "telegram" => telegram,
              "eligible" => settle?
            })

          (system_home = RoundQuery.internal_system_reply_targets(origin)) != [] ->
            Map.merge(common, %{
              "kind" => "internal_system",
              "targets" => system_home,
              "eligible" => settle?
            })

          true ->
            nil
        end
      end
    else
      task = RoundQuery.task_reply_targets(origin)

      if key.("role") === "worker" and task != [] do
        Map.merge(common, %{
          "kind" => "agent_task",
          "targets" => task,
          "eligible" => settle?
        })
      else
        nil
      end
    end
  end

  def table do
    [
      {"guard_failure_local_settlement", fn state, _ -> guard_local_settlement(state) end},
      {"guard_failure_prepare", &guard_prepare/2},
      {"guard_failure_cleanup_targets",
       fn state, _ -> RoundQuery.guard_cleanup_targets(state) end},
      {"guard_failure_cleanup_events", &guard_cleanup_events/2},
      {"guard_failure_settlement",
       fn state, args ->
         case args do
           {result, events} ->
             guard_settlement(
               state,
               if(result === nil, do: [], else: [result]),
               Data.as_list(events)
             )

           _ ->
             Effect.fail(:function_clause)
         end
       end},
      {"onboarding_authority_required?",
       fn state, _ -> is_map(RoundQuery.onboarding_scope(state)) end},
      {"settle_tool_batch", &batch/2},
      {"terminal_settlement",
       fn state, args ->
         case args do
           {record, result, events_raw} ->
             events = Data.as_list(events_raw)

             case terminal(state, record, result, events) do
               nil ->
                 case guard_settlement(state, if(result === nil, do: [], else: [result]), events) do
                   nil ->
                     id = RoundQuery.value_of(result, "id")

                     if result !== nil and
                          id in notice_ids(Data.field(state, :runtime_failure_reply)) do
                       without_wake(events, id)
                     else
                       nil
                     end

                   settled_evts ->
                     settled_evts
                 end

               term_evts ->
                 term_evts
             end

           _ ->
             Effect.fail(:function_clause)
         end
       end},
      {"onboarding_settlement",
       fn state, args ->
         case args do
           {results, events, router} ->
             onboarding(state, Data.as_list(results), Data.as_list(events), Data.truthy?(router))

           _ ->
             Effect.fail(:function_clause)
         end
       end},
      {"onboarding_async_settlement",
       fn state, args ->
         case args do
           {pending, result, events, router} ->
             scope = RoundQuery.onboarding_scope(state)

             if not is_map(scope) or
                  RoundQuery.value_of(pending, "trusted_origin_source_message_ids") !==
                    Map.get(scope, "context_source_message_ids") do
               nil
             else
               onboarding(
                 state,
                 [result],
                 without_wake(Data.as_list(events), RoundQuery.value_of(pending, "tool_call_id")),
                 Data.truthy?(router)
               )
             end

           _ ->
             Effect.fail(:function_clause)
         end
       end},
      {"settlement_ready?", fn state, _ -> ready?(state) end},
      {"settlement_completed?", fn _, events -> settled?(Data.as_list(events)) end},
      {"terminal_reply_context", &reply_context/2}
    ]
  end
end
