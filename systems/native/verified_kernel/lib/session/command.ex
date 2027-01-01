defmodule SalixVerifiedKernel.Session.Command do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{
    Activity,
    Data,
    Effect,
    Kernel,
    Metadata,
    Recovery,
    Replies,
    StorageDelta
  }

  alias SalixVerifiedKernel.Session.Query.Reply, as: ReplyQuery
  alias SalixVerifiedKernel.Session.Query.Round, as: RoundQuery
  alias SalixVerifiedKernel.Session.Query.State, as: StateQuery

  def finish(result, checkpoint \\ nil), do: {:return, result, checkpoint}

  def perform({:write, _, _} = request, continuation),
    do: {:perform, request, {"durable_fence", continuation}}

  def perform(request, continuation), do: {:perform, request, continuation}

  defp value(data, name) do
    Data.default(Data.get_atom_key(data, name), Data.get_in_map(data, name))
  end

  def compact(pairs) do
    Enum.reduce(pairs, %{}, fn {k, v}, acc ->
      if is_nil(v), do: acc, else: Map.put(acc, k, v)
    end)
  end

  def wait_timeout(state, args) do
    wait = Data.field(state, :wait)

    if not is_map(wait) do
      nil
    else
      case StateQuery.wait_identity(wait) do
        {:ok, identity} ->
          allowed? =
            case args do
              {expected, _} -> expected == identity
              _ -> Data.truthy?(RoundQuery.wait_expired?(state))
            end

          if not allowed? do
            nil
          else
            source =
              case args do
                {_, s} -> s
                _ -> nil
              end

            wait = Data.stringify(wait)
            now = Data.integer_value(Effect.observe(:time))
            deadline = Data.get_in_map(wait, "deadline_ms")
            timeout = Data.get_in_map(wait, "timeout_seconds")

            base_pairs =
              Enum.map(
                [
                  "reason",
                  "timeout_seconds",
                  "deadline_ms",
                  "source",
                  "tool_call_id",
                  "tool_call_ids"
                ],
                fn name -> {name, Data.get_in_map(wait, name)} end
              )

            elapsed =
              if is_integer(deadline) and is_integer(timeout) do
                max(0, now - deadline + timeout * 1000)
              end

            overdue = if is_integer(deadline), do: max(0, now - deadline)

            facts =
              compact(
                base_pairs ++
                  [
                    {"wait_id", identity},
                    {"elapsed_ms", elapsed},
                    {"overdue_ms", overdue}
                  ]
              )

            facts =
              facts
              |> Data.entries()
              |> Enum.reject(fn {_k, v} -> v === "" end)
              |> Map.new()

            source =
              if Data.truthy?(source) do
                source
              else
                session = Data.string_chars!(Data.field(state, :session_id))
                if not is_binary(session) or not is_binary(identity), do: Effect.fail(:badarg)
                "wait-timeout:" <> session <> ":" <> identity
              end

            payload =
              facts
              |> Map.put("type", "wait_expired")
              |> Map.put("summary", "wait timeout reached")
              |> Map.put(
                "content",
                "wait timeout reached with no new input; if you still wait for a delegated Task or a running tool, call wait_for again and let its report wake you instead of reading the conversation"
              )
              |> Map.put("source_refs", facts)
              |> Map.put("runtime_message_id", source)

            %{
              "type" => "queue_append",
              "session_id" => Data.field(state, :session_id),
              "kind" => "runtime_message",
              "wake" => true,
              "dedupe_key" => source,
              "created_at" => div(now, 1000),
              "payload" => payload
            }
          end

        _ ->
          nil
      end
    end
  end

  defp llm_retry(state, {metadata, hwm}) do
    if is_binary(
         Data.get_in_map(Data.field(state, :runtime_failure_reply), "notification_outcome")
       ) do
      metadata
    else
      attempt = Data.integer_value(Activity.failure_count(state)) + 1
      cap = Effect.observe({:config, :salix_agent, :llm_failure_activation_cap, 3})

      if Data.get_in_map(metadata, "retryable") !== true or not is_integer(cap) or cap <= 0 or
           attempt >= cap or
           Data.integer_value(Data.field(state, :next_message_id)) - 1 != Data.integer_value(hwm) do
        metadata
      else
        base = Effect.observe({:config, :salix_agent, :llm_activation_retry_base_ms, 5000})
        base = if is_integer(base) and base > 0, do: min(base, 30_000), else: 5000
        exp = min(max(attempt - 1, 0), 10)
        delay = min(base * Integer.pow(2, exp), 30_000)
        Map.put(metadata, "retry_at_ms", Data.integer_value(Effect.observe(:time)) + delay)
      end
    end
  end

  defp llm_retry(_state, _args), do: Effect.fail(:function_clause)

  defp optional_map(data, name) do
    item = value(data, name)
    if is_map(item), do: Data.stringify(item), else: nil
  end

  def initial_attrs(payload) do
    base =
      Enum.map(
        ["name", "hidden", "created_at", "platform", "source_session_id", "source_schedule_id"],
        fn name -> {name, value(payload, name)} end
      )

    compact(
      base ++
        [
          {"billing_context", optional_map(payload, "billing_context")},
          {"task_origin", optional_map(payload, "task_origin")},
          {"model", optional_map(payload, "model")}
        ]
    )
  end

  defp attachment?(item) do
    accepted = fn type_k, path_k, file_k, env_k ->
      path = Data.get_in_map(item, path_k)
      file = Data.get_in_map(item, file_k)
      kind = Data.get_in_map(item, type_k)

      (kind === "file" and is_binary(path) and path !== "") or
        (kind === "image" and Data.get_in_map(file, env_k) === "vfs" and
           is_binary(Data.get_in_map(file, path_k)) and Data.get_in_map(file, path_k) !== "")
    end

    is_map(item) and
      (accepted.(:type, :path, :file_ref, :environment_id) or
         accepted.("type", "path", "file_ref", "environment_id"))
  end

  def input_event(session_id, source, payload, now) do
    refs =
      payload
      |> value("trusted_attachment_refs")
      |> Data.wrap()
      |> Enum.filter(&attachment?/1)
      |> Enum.map(&Data.stringify/1)

    arrived = value(payload, "delivered_at_ms")
    arrived = if is_integer(arrived) and arrived > 0, do: arrived, else: nil

    body =
      compact([
        {"source_message_id", source},
        {"role", Data.default(value(payload, "role"), "user")},
        {"content", value(payload, "content")},
        {"created_at", value(payload, "created_at")},
        {"delivered_at_ms", arrived},
        {"input_time", value(payload, "input_time")},
        {"trusted_attachment_refs", if(refs == [], do: nil, else: refs)},
        {"trusted_origin", optional_map(payload, "trusted_origin")},
        {"billing_context", optional_map(payload, "billing_context")},
        {"provider_reply_obligation", optional_map(payload, "provider_reply_obligation")}
      ])

    wake =
      Data.get_in_map(payload, :no_wake) !== true and Data.get_in_map(payload, "no_wake") !== true

    compact([
      {"type", "queue_append"},
      {"session_id", session_id},
      {"kind", "user_message"},
      {"dedupe_key", source},
      {"wake", wake},
      {"created_at", Data.default(value(payload, "created_at"), now)},
      {"payload", body}
    ])
  end

  def pre_input_event(session_id, activation_source, payload) do
    compact([
      {"type", "queue_append"},
      {"session_id", session_id},
      {"kind", "user_message"},
      {"wake", false},
      {"dedupe_key", value(payload, "source_message_id")},
      {"created_at", value(payload, "created_at")},
      {"payload",
       compact([
         {"source_message_id", value(payload, "source_message_id")},
         {"activation_source_message_id", activation_source},
         {"role", Data.default(value(payload, "role"), "user")},
         {"content", value(payload, "content")},
         {"created_at", value(payload, "created_at")}
       ])}
    ])
  end

  def write_input(events, notify_input? \\ true) do
    perform(
      {:write, events, []},
      if(notify_input?, do: {"input_written", events}, else: "log_written")
    )
  end

  def project(state, events) do
    Enum.reduce(events, state, fn event, acc ->
      {next, normalized} = Kernel.prepare_trusted(acc, event)

      case normalized do
        nil -> next
        norm -> Activity.after_event(acc, next, norm)
      end
    end)
  end

  def projected(state, {events, hwm, _, _}) do
    state = project(state, Data.as_list(events))

    if is_integer(hwm) and hwm >= 0 do
      project(state, [%{"type" => "bump_hwm", "hwm" => hwm}])
    else
      state
    end
  end

  def projected(_state, _args), do: Effect.fail(:function_clause)

  def decision_projected(state, {events, hwm, x, y} = args) do
    items = Data.as_list(events)

    queue_event? = fn event ->
      Data.get_in_map(event, "type") in ["queue_ack", "queue_consume"]
    end

    tail = items |> Enum.reverse() |> Enum.take_while(queue_event?) |> Enum.reverse()

    if tail == [] or not (is_map(state) and Map.has_key?(state, :async_result_refs)) do
      projected(state, args)
    else
      body = Enum.take(items, length(items) - length(tail))
      before = project(state, body)

      before =
        if is_map(before) and Map.has_key?(before, :async_result_refs) do
          Data.put(before, :async_result_refs, %{})
        else
          before
        end

      projected(before, {tail, hwm, x, y})
    end
  end

  def decision_projected(_state, _args), do: Effect.fail(:function_clause)

  def activation_fast(state) do
    waiting? = StateQuery.waiting?(state)

    cond do
      Data.field(state, :status) === :active or StateQuery.pending_visible_reply?(state) or
        is_integer(StateQuery.retry_at(state)) or Activity.repair_exhausted?(state) or
          Data.truthy?(RoundQuery.wait_expired?(state)) ->
        :fallback

      waiting? and Data.get_in_map(Data.field(state, :wait), "source") !== "auto_wait" ->
        :fallback

      true ->
        queued? = StateQuery.has_unacked_wakeable?(state)

        cond do
          waiting? and not queued? ->
            :fallback

          not (queued? or StateQuery.needs_continuation?(state) or
                   StateQuery.has_unprocessed_stable_work?(state)) ->
            :idle

          true ->
            case StateQuery.materialize(state, 100) do
              {events, wake, hwm} ->
                next = decision_projected(state, {events, hwm, nil, nil})

                cond do
                  waiting? and StateQuery.waiting?(next) ->
                    :fallback

                  queued? and
                      (not (Data.truthy?(wake) or StateQuery.has_unprocessed_stable_work?(next)) or
                         Activity.repair_exhausted?(next) or
                         StateQuery.model_guard_exhausted?(next)) ->
                    :fallback

                  true ->
                    {:activate, events, hwm}
                end

              _ ->
                Effect.fail(:function_clause)
            end
        end
    end
  end

  defp activation_next(state, _router) do
    cond do
      Data.field(state, :status) === :active ->
        {:error,
         {:unrepaired_active_round, Data.field(state, :agent_id), Data.field(state, :session_id)}}

      Data.truthy?(RoundQuery.wait_expired?(state)) ->
        :expire

      StateQuery.has_unacked_wakeable?(state) ->
        :materialize

      Activity.repair_exhausted?(state) and not StateQuery.has_unprocessed_stable_work?(state) ->
        :idle

      StateQuery.waiting?(state) ->
        :wait

      true ->
        retry_at = StateQuery.retry_at(state)

        cond do
          is_integer(retry_at) ->
            if Data.at_most?(retry_at, Effect.observe(:time)),
              do: :resume,
              else: {:retry, retry_at}

          StateQuery.needs_continuation?(state) ->
            :resume

          StateQuery.has_unprocessed_stable_work?(state) ->
            :run

          true ->
            :idle
        end
    end
  end

  defp materialization_outcome(state, next, mode, wake) do
    cond do
      mode === :run ->
        :run

      Data.truthy?(wake) and RoundQuery.guard_disposition_pending?(next) ->
        :run

      Data.truthy?(wake) and Activity.repair_exhausted?(next) ->
        :idle

      Data.truthy?(wake) and not StateQuery.model_guard_exhausted?(next) ->
        :run

      Data.field(next, :queue_ack_id) != Data.field(state, :queue_ack_id) ->
        :continue

      StateQuery.waiting?(next) ->
        :wait

      StateQuery.has_unprocessed_stable_work?(next) ->
        :run

      true ->
        :idle
    end
  end

  def materialization_plan(state, {leading, mode}) do
    leading_list = Data.as_list(leading)

    case StateQuery.materialize(project(state, leading_list), 100) do
      {events, wake, hwm} ->
        combined = leading_list ++ Data.as_list(events)
        next = decision_projected(state, {combined, hwm, nil, nil})
        outcome = materialization_outcome(state, next, mode, wake)
        {combined, hwm, outcome}

      _ ->
        Effect.fail(:function_clause)
    end
  end

  def materialization_plan(_state, _args), do: Effect.fail(:function_clause)

  def revision_plan(state, mode) do
    cond do
      mode === :fast ->
        activation_fast(state)

      mode === :expire ->
        expired = wait_timeout(state, nil)
        leading = if is_nil(expired), do: [], else: [expired]
        materialization_plan(state, {leading, :until_wake})

      mode in [:run, :until_wake] ->
        materialization_plan(state, {[], mode})

      true ->
        Effect.fail(:invalid_observation)
    end
  end

  defp direct_ready(state) do
    cond do
      Activity.repair_exhausted?(state) ->
        {:error, :visible_reply_repair_exhausted}

      StateQuery.unacked_items(state) != [] ->
        {:error, :activation_required}

      true ->
        reasons = Data.as_list(StateQuery.work_reasons(state))

        cond do
          reasons == [] ->
            :ok

          "active_round" in reasons ->
            {:error, :session_busy}

          "wait_deadline" in reasons ->
            {:error, :session_waiting}

          Enum.all?(
            reasons,
            &(&1 in ["process_local_background_tool_run", "external_callback_tool_call"])
          ) ->
            {:error, :session_has_background_tool_work}

          true ->
            {:error, :activation_required}
        end
    end
  end

  def round_presentation(state) do
    err = fn reason -> {:error, {:visible_reply_authorization_retry, reason}} end
    candidate = ReplyQuery.activation_candidate(state)
    scope = Data.field(state, :visible_reply_activation_scope)
    phase = ReplyQuery.phase(state)
    guard = ReplyQuery.guard(state)
    required = StateQuery.repair_required?(state)

    case candidate do
      {:ok, cand} ->
        cond do
          not is_map(scope) ->
            err.(:activation_scope_missing)

          not Replies.valid_scope?(scope) or
              not Data.truthy?(ReplyQuery.scopes_equivalent?({cand, scope})) ->
            err.(:activation_scope_mismatch)

          true ->
            {:ok, scope, phase, guard, required}
        end

      _ ->
        {:ok, nil, phase, guard, required}
    end
  end

  defp activation_error(reason, checkpoint) do
    finish({:error, {:visible_reply_authorization_retry, reason}}, checkpoint)
  end

  def activated(state, details) do
    current = Data.field(state, :visible_reply_activation_scope)
    retired = Data.get_in_map(details, :retired_scope)
    replaced = Data.get_in_map(details, :replaced_scope)

    scope =
      cond do
        is_map(retired) and is_nil(current) ->
          retired

        is_map(replaced) and
            value(replaced, "response_identity") != value(current, "response_identity") ->
          replaced

        true ->
          nil
      end

    if is_map(scope) do
      perform({:draft_clear, scope}, "activated")
    else
      finish(:ok)
    end
  end

  def commit_activation(
        state,
        session,
        {leading, hwm, prompt, active},
        events,
        details,
        checkpoint
      ) do
    candidate = project(session, Data.as_list(events))

    {prompt_events, _} = ReplyQuery.prompt_snapshot(candidate, prompt)

    status = %{
      "type" => "status",
      "session_id" => Data.field(state, :session_id),
      "status" => "active"
    }

    prompt_list = Data.as_list(prompt_events)

    all =
      Data.as_list(leading) ++
        Data.as_list(events) ++
        if(Data.truthy?(active), do: prompt_list ++ [status], else: [])

    if all == [] do
      activated(state, details)
    else
      opts = [{:hwm, hwm}, {:on_conflict, :error}]
      perform({:write, all, opts}, {"activation_written", details, checkpoint, active})
    end
  end

  def commit_activation(_state, _session, _args, _events, _details, _checkpoint),
    do: Effect.fail(:function_clause)

  def retire_activation(state, session, args) do
    now_sec = div(Data.integer_value(Effect.observe(:time)), 1000)

    {events, details} =
      ReplyQuery.activation_retirement(session, {Data.field(state, :session_id), now_sec})

    commit_activation(state, session, args, events, details, nil)
  end

  def install_activation(state, session, args, candidate, checkpoint) do
    now_sec = div(Data.integer_value(Effect.observe(:time)), 1000)

    case ReplyQuery.activation_start(
           session,
           {candidate, Data.field(state, :session_id), now_sec}
         ) do
      {:ok, events, _, details} ->
        commit_activation(state, session, args, events, details, checkpoint)

      {:error, reason} ->
        activation_error(reason, checkpoint)
    end
  end

  def authorized_activation(state, session, args, candidate) do
    case ReplyQuery.reusable_scope(session, candidate) do
      {:ok, current} ->
        commit_activation(state, session, args, [], %{scope: current}, candidate)

      _ ->
        identity = value(candidate, "response_identity")

        if not is_nil(identity) do
          if not Replies.valid_response_identity?(identity) do
            activation_error(:invalid_response_identity, candidate)
          else
            install_activation(
              state,
              session,
              args,
              Data.put(candidate, "response_identity", identity),
              candidate
            )
          end
        else
          perform({:random, 18}, {"activation_entropy", args, candidate})
        end
    end
  end

  def activate(state, args, checkpoint) do
    session = projected(state, args)

    case ReplyQuery.activation_candidate(session) do
      {:ok, candidate} ->
        if is_map(checkpoint) and
             Data.truthy?(ReplyQuery.scopes_equivalent?({checkpoint, candidate})) do
          authorized_activation(state, session, args, checkpoint)
        else
          perform({:authorize, candidate}, {"activation_authorized", args, candidate})
        end

      _ ->
        retire_activation(state, session, args)
    end
  end

  defp recover(state, checkpoint) do
    now_sec = div(Data.integer_value(Effect.observe(:time)), 1000)

    case ReplyQuery.abort_pending_reply(state, {Data.field(state, :session_id), now_sec}) do
      {:ok, events, hwm, intent} ->
        perform({:write, events, [{:hwm, hwm}]}, {"recovered", value(intent, "scope")})

      _ ->
        finish(Recovery.observe_session(state, checkpoint))
    end
  end

  @allowed_input_types [
    "queue_append",
    "runtime_message",
    "delivery",
    "session_log_message",
    "transcript_seed",
    "session_created",
    "vfs_write",
    "vfs_delete",
    "vfs_copy"
  ]

  @lifecycle_timestamp_types [
    "session_created",
    "status",
    "activity_status",
    "wait_set",
    "wait_clear"
  ]

  @workspace_event_types ["vfs_write", "vfs_delete", "vfs_copy"]

  def input_event_allowed?(event) do
    kind = Data.get_in_map(event, "type")

    kind in @allowed_input_types or
      (kind === "session_event" and Data.get_in_map(event, "kind") === "context")
  end

  def timestamp_lifecycle(event, now) do
    if Data.get_in_map(event, "type") in @lifecycle_timestamp_types and
         not is_integer(Data.get_in_map(event, "created_at")) do
      Data.put(event, "created_at", now)
    else
      event
    end
  end

  def input_events(entry) do
    payload = value(entry, "payload")

    raw_events =
      if is_map(payload) and Map.has_key?(payload, :events) do
        Map.get(payload, :events)
      else
        Data.default(Data.get_in_map(payload, "events"), [])
      end

    events = raw_events |> Data.as_list() |> Enum.map(&Data.stringify/1)
    now = div(Data.integer_value(Effect.observe(:time)), 1000)
    Enum.map(events, &timestamp_lifecycle(&1, now))
  end

  def input_identity_groups(event), do: StorageDelta.identity_groups(event)

  def input_identities_distinct?(events) do
    keys =
      events
      |> Enum.map(&input_identity_groups/1)
      |> List.flatten()

    length(Data.uniq(keys)) == length(keys)
  end

  def commit_input(state, entry, trailing, notify_input?) do
    payload = value(entry, "payload")
    source = value(entry, "source_message_id")
    agent_id = Data.field(state, :agent_id)
    session_id = Data.field(state, :session_id)
    events = input_events(entry)

    cond do
      not Enum.all?(events ++ trailing, &input_event_allowed?/1) ->
        finish({:error, :invalid_delivery_events})

      not input_identities_distinct?(events ++ trailing) ->
        finish({:error, :invalid_delivery_events})

      true ->
        workspace = Enum.filter(events, &(Data.get_in_map(&1, "type") in @workspace_event_types))

        non_ws =
          Enum.reject(events, &(Data.get_in_map(&1, "type") in @workspace_event_types)) ++
            trailing

        write = write_input(non_ws, notify_input?)

        if workspace == [] do
          write
        else
          source_bytes = Data.string_chars!(source)

          if not is_binary(agent_id) or not is_binary(session_id) or not is_binary(source_bytes) do
            Effect.fail(:badarg)
          end

          operation_id =
            "delivery-workspace:" <> agent_id <> ":" <> session_id <> ":" <> source_bytes

          metadata =
            compact([
              {"source_message_id", source_bytes},
              {"session_id", session_id},
              {"event_count", length(workspace)}
            ])

          perform(
            {:workspace, operation_id, metadata, workspace,
             Data.default(value(payload, "billing_context"), %{})},
            {"input_workspace", non_ws, notify_input?}
          )
        end
    end
  end

  defp log_input(state, entry) do
    payload = value(entry, "payload")
    role = value(payload, "role")

    if role in ["user", "runtime", :user, :runtime] do
      finish({:error, {:invalid_session_log_role, role}})
    else
      now_sec = div(Data.integer_value(Effect.observe(:time)), 1000)

      event =
        compact([
          {"type", "session_log_message"},
          {"session_id", Data.field(state, :session_id)},
          {"message_id", value(payload, "message_id")},
          {"role", "event"},
          {"content", value(payload, "content")},
          {"source_message_id", value(entry, "source_message_id")},
          {"dedupe_key", value(payload, "dedupe_key")},
          {"created_at", Data.default(value(payload, "created_at"), now_sec)}
        ])

      commit_input(state, entry, [event], false)
    end
  end

  def duplicate_input, do: perform(:durable_fence, "input_duplicate_fenced")

  def input(state, {entry, born}) do
    payload = value(entry, "payload")
    source = value(entry, "source_message_id")
    limit = Effect.observe({:config, :salix_agent, :session_input_queue_limit, 1000})

    case RoundQuery.delivery_admission(state, {source, payload, limit}) do
      :duplicate ->
        duplicate_input()

      :saturated ->
        finish({:error, :saturated})

      _ ->
        session_id = Data.field(state, :session_id)
        now = div(Data.integer_value(Effect.observe(:time)), 1000)

        created =
          payload
          |> initial_attrs()
          |> Map.put("type", "session_created")
          |> Map.put("session_id", session_id)
          |> timestamp_lifecycle(now)

        event = input_event(session_id, source, payload, now)
        human? = StateQuery.human_source_wakeable?(event)
        activation_source = if human?, do: source, else: nil

        pre =
          payload
          |> value("pre_deliveries")
          |> Data.wrap()
          |> Enum.filter(&is_map/1)
          |> Enum.map(&pre_input_event(session_id, activation_source, &1))

        events = if(Data.truthy?(born), do: [created], else: []) ++ pre ++ [event]
        commit_input(state, entry, events, true)
    end
  end

  def input(_state, _args), do: Effect.fail(:function_clause)

  def conversation_frontier(source),
    do: %{"type" => "conversation_source_advance", "source" => source}

  def with_conversation_frontier(source, result),
    do: with_conversation_trailing([conversation_frontier(source)], result)

  def with_conversation_trailing(
        trailing,
        {:perform, {:write, events, options}, {"durable_fence", continuation}}
      )
      when is_list(events) and is_list(trailing) do
    batch = events ++ trailing
    cont = if continuation === "log_written", do: continuation, else: {"input_written", batch}
    perform({:write, batch, options}, cont)
  end

  def with_conversation_trailing(
        trailing,
        {:perform, request, {"input_workspace", events, notify_input?}}
      )
      when is_list(events) and is_list(trailing) do
    perform(
      request,
      {"input_workspace", events ++ trailing, notify_input?}
    )
  end

  def with_conversation_trailing(_trailing, result), do: result

  def duplicate_input?({:perform, :durable_fence, "input_duplicate_fenced"}), do: true
  def duplicate_input?(_), do: false

  def conversation_input(state, {entry, _} = args) do
    progress = value(entry, "conversation_source")

    if not is_map(progress) do
      finish({:error, :conversation_source_gap})
    else
      sources = Data.default(Data.field(state, :conversation_sources), %{})

      previous =
        Data.default(Data.get_in_map(sources, Data.get_in_map(progress, "participant_id")), %{})

      before = Metadata.conversation_source_before(previous, progress)
      seq = Data.get_in_map(progress, "seq")

      cond do
        not is_binary(Data.get_in_map(progress, "participant_id")) or
          Data.get_in_map(progress, "generation") != Data.field(state, :session_id) or
          (previous != %{} and
             Data.get_in_map(previous, "conversation_id") !=
               Data.get_in_map(progress, "conversation_id")) or
          not is_integer(seq) or seq > Data.integer_value(before) + 1 ->
          finish({:error, :conversation_source_gap})

        seq <= Data.integer_value(before) ->
          duplicate_input()

        true ->
          scan_only? = value(entry, "conversation_scan_only") === true

          result =
            if scan_only? do
              commit_input(state, entry, [], false)
            else
              res = input(state, args)
              if duplicate_input?(res), do: write_input([], false), else: res
            end

          trailing =
            if not scan_only? and value(entry, "clear_session_model") === true and
                 not is_nil(Data.get_in_map(state, :model)) do
              [
                %{
                  "type" => "session_update",
                  "session_id" => Data.field(state, :session_id),
                  "model" => nil
                },
                conversation_frontier(progress)
              ]
            else
              [conversation_frontier(progress)]
            end

          with_conversation_trailing(trailing, result)
      end
    end
  end

  def conversation_input(_state, _args), do: Effect.fail(:function_clause)

  def input_source_keys(entry) do
    source = value(entry, "source_message_id")
    normalized = if is_map(source) or is_list(source), do: Data.stringify(source), else: source
    Data.uniq(Enum.reject([source, normalized], &Data.missing?/1))
  end

  def planned_input_events({:perform, {:write, events, _}, _}) when is_list(events), do: events

  def planned_input_events({:perform, {:workspace, _, _, _, _}, {"input_workspace", events, _}})
      when is_list(events),
      do: events

  def planned_input_events(_), do: []

  def pg_input(_state, {entry, _, _} = args) do
    keys = input_source_keys(entry)
    perform({:input_dedupe, keys}, {"pg_input_source", args, keys})
  end

  def pg_input(_state, _args), do: Effect.fail(:function_clause)

  def stage_conversation_result({:perform, {:write, events, _} = request, {"durable_fence", _}}) do
    {:perform, request, {"conversation_staged", events}}
  end

  def stage_conversation_result({:perform, request, {"input_workspace", _, _} = continuation}) do
    perform(request, {"conversation_stage_effect", continuation})
  end

  def stage_conversation_result(result), do: result

  def pg_input_source(state, {entry, born, command}, source_keys) do
    planned =
      if command in [:conversation_input, :stage_conversation] do
        conversation_input(state, {entry, born})
      else
        input(state, {entry, born})
      end

    groups = Enum.map(planned_input_events(planned), &StorageDelta.identity_groups/1)

    planned =
      if command === :stage_conversation, do: stage_conversation_result(planned), else: planned

    queried = Data.wrap(source_keys)
    keys = Enum.reject(Data.uniq(List.flatten(groups)), &(&1 in queried))

    if keys == [] do
      planned
    else
      perform({:input_dedupe, keys}, {"pg_input_ready", planned})
    end
  end

  def pg_input_source(_state, _args, _source_keys), do: Effect.fail(:function_clause)

  def resume_committed(state, {continuation, result}) do
    case continuation do
      {"pg_input_source", args, candidate} ->
        pg_input_source(state, args, candidate)

      {"input_workspace", args, candidate} ->
        if result === :ok, do: write_input(args, Data.truthy?(candidate)), else: finish(result)

      {"activation_authorized", args, candidate} ->
        case result do
          :ok ->
            authorized_activation(state, projected(state, args), args, candidate)

          :none ->
            retire_activation(state, projected(state, args), args)

          {:error, {:permanent, _}} ->
            retire_activation(state, projected(state, args), args)

          {:error, reason} ->
            activation_error(reason, nil)

          _ ->
            Effect.fail(:invalid_observation)
        end

      {"activation_entropy", args, candidate} ->
        if not is_binary(result), do: Effect.fail(:invalid_observation)

        install_activation(
          state,
          projected(state, args),
          args,
          Data.put(candidate, "response_identity", "rsp_" <> result),
          candidate
        )

      {"activation_written", details, checkpoint, active} ->
        case result do
          :ok ->
            activated(state, details)

          {:error, reason} ->
            reason =
              if Data.truthy?(active) do
                {:visible_reply_pre_llm_error, :round_status_activation, reason}
              else
                reason
              end

            activation_error(reason, checkpoint)

          _ ->
            Effect.fail(:invalid_observation)
        end

      {"pg_input_ready", events} ->
        events

      {"recovered", events} ->
        case result do
          :ok -> perform({:draft_clear, events}, "recovery_cleared")
          {:error, reason} -> finish(Recovery.outcome(:retry, "append", :settlement, reason))
          _ -> Effect.fail(:invalid_observation)
        end

      {"input_written", events} ->
        if result === :ok do
          perform({:notify, "input_accepted", events}, "input_notified")
        else
          finish(result)
        end

      "input_duplicate_fenced" ->
        if result === :ok, do: finish({:ok, :duplicate}), else: finish(result)

      "recovery_cleared" ->
        finish(Recovery.outcome(:settled))

      "log_written" ->
        if result === :ok, do: finish({:ok, :committed}), else: finish(result)

      "activated" ->
        finish(:ok)

      "input_notified" ->
        finish({:ok, :committed})

      _ ->
        Effect.fail(:invalid_observation)
    end
  end

  def resume_committed(_state, _args), do: Effect.fail(:function_clause)

  def resume(state, {continuation, result} = args) do
    case continuation do
      {"conversation_staged", next} ->
        finish(if(result === :ok, do: {:ok, :staged, next}, else: result))

      {"conversation_stage_effect", next} ->
        stage_conversation_result(resume_committed(state, {next, result}))

      {"durable_fence", next} ->
        if result === :ok do
          perform(:durable_fence, next)
        else
          resume_committed(state, {next, result})
        end

      _ ->
        resume_committed(state, args)
    end
  end

  def resume(_state, _args), do: Effect.fail(:function_clause)

  def start(state, {command, args, checkpoint}) do
    case command do
      :input -> input(state, args)
      :pg_input -> pg_input(state, args)
      :conversation_input -> conversation_input(state, args)
      :stage_conversation -> stage_conversation_result(conversation_input(state, args))
      :log -> log_input(state, args)
      :activate -> activate(state, args, checkpoint)
      :recover -> recover(state, checkpoint)
      _ -> Effect.fail(:function_clause)
    end
  end

  def start(_state, _args), do: Effect.fail(:function_clause)

  def table do
    [
      {"command", &start/2},
      {"resume_command", &resume/2},
      {"activation_fast", fn state, _ -> activation_fast(state) end},
      {"activation_next", &activation_next/2},
      {"wait_timeout_event", &wait_timeout/2},
      {"llm_retry_metadata", &llm_retry/2},
      {"materialization_plan", &materialization_plan/2},
      {"direct_round_ready", fn state, _ -> direct_ready(state) end},
      {"round_presentation", fn state, _ -> round_presentation(state) end},
      {"response_stale?",
       fn state, args ->
         case args do
           {snapshot, guard} ->
             Data.truthy?(RoundQuery.fresh_wakeable_input?(state, snapshot)) or
               Activity.repair_exhausted?(state) or
               ReplyQuery.guard(state) != guard

           _ ->
             Effect.fail(:function_clause)
         end
       end},
      {"initial_attributes", fn _state, args -> initial_attrs(args) end}
    ] ++ Recovery.table()
  end
end
