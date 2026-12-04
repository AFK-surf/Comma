defmodule SalixAgent.SessionToolExecution do
  @moduledoc false

  # Modeled in tla/salix/InternalToolCompletionOwner.tla. This value is part
  # of the durable running-call protocol, not only process-local poll state.
  @direct_poll_owner "direct_poll"
  # The provider context keys that say where a send goes (connect, chat or
  # channel), as every IM channel's default destination reads them, and its
  # thread under whichever name the provider seals it; the sender and the
  # message are not part of it (`reply_origin/1`).
  @destination_keys ~w(connect_id chat_id channel_id)
  @thread_keys ~w(message_thread_id root_message_id message_root_id thread_ts)
  @reader_tool "tool_call.get_result"
  @capability_tools ~w(permission.request location.request oauth.request_authorization runtime.auth)
  @tool_result_projection_key "_tool_result_projection"
  @tool_result_envelope_max_bytes SalixAgent.ToolResultProjection.model_envelope_max_bytes()

  alias SalixAgent.{
    AgentActor,
    AsyncToolResults,
    Handover,
    InternalSessionStore,
    ProviderReplyObligation,
    SessionToolDispatch,
    ToolResultProjection,
    VisibleReplyPolicy
  }

  alias SalixAgent.InternalSession

  require InternalSession

  @doc """
  Runs one tool in the Session. The tool acts for the person its effective
  `source_message_ids` bind (`SalixStore.ActingPerson`: credentials, sign-ins,
  personal services). `resident` is the Session owner's current state;
  without it the Session is read from the store.
  """
  def execute(
        agent_id,
        session_id,
        runtime_kind,
        source_message_ids,
        tool_name,
        attrs,
        resident \\ nil
      ) do
    with {:ok, context} <- session_context(agent_id, session_id, runtime_kind, resident),
         {:ok, config} <-
           AgentActor.runtime_session_config(agent_id, %{
             platform: context_value(context, :platform),
             session_context: context,
             runtime_kind: runtime_kind
           }) do
      source_message_ids =
        case normalize_source_ids(source_message_ids) do
          [] when runtime_kind == :internal ->
            InternalSession.query(context, :current_source_ids)

          [] ->
            normalize_source_ids(context_value(context, :active_external_source_message_ids))

          current ->
            current
        end

      acting = activation_acting(context, source_message_ids)

      tool_call = %{id: "http-tool:" <> random_id(), name: tool_name, args: attrs || %{}}

      ctx =
        tool_context(
          agent_id,
          session_id,
          runtime_kind,
          source_message_ids,
          acting,
          config,
          context
        )

      with {:ok, admission} <- admit_direct_capability(tool_call, ctx, runtime_kind) do
        {[result], pending_async} =
          SessionToolDispatch.execute_with_async_window([tool_call], ctx)

        result = close_inline_admission(result, pending_async, admission)

        {result, pending_async} =
          stamp_direct_poll_ownership(result, pending_async, runtime_kind)

        persist_inline? =
          is_map(admission) and pending_async == [] and not external_callback_handoff?(result)

        result_source =
          if persist_inline?,
            do: AsyncToolResults.operation_source(:internal),
            else: operation_source(runtime_kind, "http-tool")

        with :ok <- validate_result(result),
             {:ok, result} <-
               SalixAgent.WorkspaceEvents.commit_result(
                 agent_id,
                 session_id,
                 result,
                 result_source,
                 store_result: persist_inline?
               ) do
          {:ok, SalixAgent.Tools.strip_deferred_tool_observations(result), pending_async,
           result[:events] || result["events"] || [], result}
        end
      end
    end
  end

  # Direct capability calls need the same durable address as assistant-owned
  # dispatch. The request may be created before its callback handoff is committed.
  defp admit_direct_capability(%{name: name} = call, ctx, :internal)
       when name in @capability_tools do
    case SessionToolDispatch.plan_async_intent([call], ctx) do
      {:ok, [planned]} ->
        {planned, []} = stamp_direct_poll_ownership(planned, [], :internal)
        events = planned[:events] || planned["events"] || []

        case InternalSessionStore.commit(ctx.agent_id, ctx.session_id, events) do
          {:ok, _} -> {:ok, Enum.find(events, &(&1["type"] == "async_tool_call_started"))}
          {:error, _} = error -> error
        end

      :fallback ->
        {:ok, nil}
    end
  end

  defp admit_direct_capability(_call, _ctx, _runtime_kind), do: {:ok, nil}

  @doc false
  # A direct capability call run outside the Session
  # (`SalixAgent.ExternalToolCall`) is admitted as `execute/8` admits it: its
  # planned, direct-poll-owned events, which the caller commits on the
  # Session owner before the tool runs. `{:ok, events, admission}`, or
  # `:none` for any other tool.
  def plan_direct_capability(%{name: name} = call, ctx) when name in @capability_tools do
    case SessionToolDispatch.plan_async_intent([call], ctx) do
      {:ok, [planned]} ->
        {planned, []} = stamp_direct_poll_ownership(planned, [], :internal)
        events = planned[:events] || planned["events"] || []
        {:ok, events, Enum.find(events, &(&1["type"] == "async_tool_call_started"))}

      :fallback ->
        :none
    end
  end

  def plan_direct_capability(_call, _ctx), do: :none

  @doc false
  # The settled result of an admitted direct capability call, as `execute/8`
  # closes it: `{result, store_result?}`.
  def close_direct_capability(result, admission) when is_map(admission) do
    result = close_inline_admission(result, [], admission)
    {result, not external_callback_handoff?(result)}
  end

  defp close_inline_admission(result, [], admission) when is_map(admission) do
    if external_callback_handoff?(result) do
      result
    else
      events = AsyncToolResults.internal_poll_events(admission, result)
      Map.put(result, :events, events)
    end
  end

  defp close_inline_admission(result, _pending, _admission), do: result

  def complete_surface(agent_id, session_id, runtime_kind, call, tool_call_id, result, meta) do
    result =
      result
      |> normalize_surface_result(tool_call_id, meta)
      |> VisibleReplyPolicy.inherit_result_origin(call)
      |> VisibleReplyPolicy.inherit_result_origin(meta)
      |> drop_policy_transition_fields()
      |> VisibleReplyPolicy.label_result()

    stored = SalixAgent.Tools.strip_deferred_tool_observations(result)

    # Archive boundary 5, callback arm. A THIRD settlement path, distinct from
    # both Tools.execute and begin_async_tool_terminal: a result arriving from
    # off-node via SalixAgent.complete_async_tool_call/6. Its producers include
    # human capability approvals and OAuth grant callbacks — among the most
    # audit-relevant items in the system.
    #
    # Everything is passed RAW; the emitter extracts. Digging into `call` here
    # is what broke the JavaScript-host wake path, because `call` can be a
    # keyword list and Access on one rejects binary keys.
    SalixAgent.EventArchive.Emit.callback_tool_result(
      agent_id,
      session_id,
      call,
      tool_call_id,
      meta,
      result
    )

    with :ok <- validate_result(result),
         {:ok, committed} <-
           SalixAgent.WorkspaceEvents.commit_result(
             agent_id,
             session_id,
             stored,
             operation_source(runtime_kind, "surface-async-tool-result")
           ) do
      pending =
        call
        |> Map.put("session_id", session_id)
        |> Map.put("tool_call_id", tool_call_id)
        |> Map.put("tool_name", value(meta, "tool_name") || call["tool_name"])

      callback_handoff? = external_callback_handoff?(committed)

      events =
        cond do
          callback_handoff? and direct_poll_owned?(runtime_kind, pending) ->
            direct_poll_handoff_events(pending, committed)

          callback_handoff? ->
            # The process-local job only discovered that the business tool has
            # handed ownership to an external callback. Keep the same running
            # tool-call identity and replace its lifecycle metadata; emitting an
            # async_tool_call_completed event here would falsely terminalize it.
            callback_handoff_events(runtime_kind, pending, committed)

          direct_poll_owned?(runtime_kind, pending) ->
            SalixAgent.AsyncToolResults.internal_poll_events(pending, committed)

          true ->
            runtime_kind
            |> async_events(pending, committed)
            |> visible_reply_policy_events(agent_id, session_id, runtime_kind, committed)
        end

      events =
        maybe_append_provider_reply_resolution(
          events,
          runtime_kind,
          pending,
          committed,
          callback_handoff?
        )

      {:ok, events,
       %{
         "status" =>
           if(callback_handoff?,
             do: "running",
             else: SalixAgent.AsyncToolResults.status(committed)
           ),
         "tool_call_id" => tool_call_id
       }, pending, result}
    end
  end

  # FORMAL-SPEC: tla/salix/InternalAsyncResultProjection.tla. For an oversized
  # internal async result, WorkspaceEvents first owns the stable source/ref;
  # the returned event list publishes source + terminal + capsule in one
  # Session CAS, and recovered_internal_events/2 reuses that exact identity.
  def commit_async(agent_id, session_id, runtime_kind, pending, result) do
    result =
      result
      |> Map.put_new(:id, pending.tool_call_id)
      |> VisibleReplyPolicy.inherit_result_origin(pending)
      |> drop_policy_transition_fields()
      |> VisibleReplyPolicy.label_result()

    observed_result = result

    with {:ok, result} <-
           prepare_async_tool_result_projection(
             agent_id,
             session_id,
             runtime_kind,
             pending,
             result
           ),
         stored = SalixAgent.Tools.strip_deferred_tool_observations(result),
         :ok <- validate_result(result),
         {:ok, committed} <-
           SalixAgent.WorkspaceEvents.commit_result(
             agent_id,
             session_id,
             stored,
             SalixAgent.AsyncToolResults.operation_source(runtime_kind),
             store_result: true
           ),
         callback_handoff? = external_callback_handoff?(committed),
         {:ok, events} <-
           committed_async_events(
             agent_id,
             session_id,
             runtime_kind,
             pending,
             committed,
             callback_handoff?
           ) do
      events =
        maybe_append_provider_reply_resolution(
          events,
          runtime_kind,
          pending,
          committed,
          callback_handoff?
        )

      {:ok, events, observed_result}
    end
  end

  @doc false
  # Mutation-free results and their content share the Session terminal CAS.
  # Actual workspace mutations retain their durable operation receipt, which
  # must complete before the Session terminal can become authoritative.
  def prepare_internal_async_commit(
        agent_id,
        session_id,
        pending,
        result,
        session
      )
      when InternalSession.is_session(session) do
    result =
      result
      |> Map.put_new(:id, pending.tool_call_id)
      |> VisibleReplyPolicy.inherit_result_origin(pending)
      |> drop_policy_transition_fields()
      |> VisibleReplyPolicy.label_result()

    observed_result = result

    with {:ok, result} <- prepare_async_tool_result_projection(session, pending, result),
         stored = SalixAgent.Tools.strip_deferred_tool_observations(result),
         :ok <- validate_result(result),
         {:ok, committed, workspace_commit} <-
           SalixAgent.WorkspaceEvents.prepare_result_commit(
             agent_id,
             session_id,
             stored,
             SalixAgent.AsyncToolResults.operation_source(:internal),
             store_result: true,
             session_result: not external_callback_handoff?(stored),
             billing_context: value(pending, "billing_context") || %{},
             entrypoint: "storage_write",
             actor_type: value(pending, "actor_type") || "tool"
           ),
         callback_handoff? = external_callback_handoff?(committed),
         {:ok, events} <-
           committed_internal_async_events(
             session,
             pending,
             committed,
             callback_handoff?
           ) do
      events =
        maybe_append_provider_reply_resolution(
          events,
          :internal,
          pending,
          committed,
          callback_handoff?
        )

      events =
        SalixAgent.TerminalReply.settle(session, pending, observed_result, events) ||
          SalixAgent.TerminalReply.settle_onboarding_async(
            session,
            pending,
            observed_result,
            events
          ) || events

      events = List.wrap(pending[:round_progress_event]) ++ events

      {:ok, events, observed_result, workspace_commit}
    end
  end

  def emit_result(result), do: SalixAgent.Tools.emit_deferred_tool_observations([result])

  @doc false
  def recovered_internal_events(pending, result) when is_map(pending) and is_map(result) do
    callback_handoff? = external_callback_handoff?(result)

    events =
      cond do
        callback_handoff? and direct_poll_owned?(:internal, pending) ->
          direct_poll_handoff_events(pending, result)

        callback_handoff? ->
          callback_handoff_events(:internal, pending, result)

        direct_poll_owned?(:internal, pending) ->
          SalixAgent.AsyncToolResults.internal_poll_events(pending, result)

        true ->
          recovered_internal_terminal_events(pending, result)
      end

    maybe_append_provider_reply_resolution(
      events,
      :internal,
      pending,
      result,
      callback_handoff?
    )
  end

  def recovered_internal_events(pending, result, session) do
    events = recovered_internal_events(pending, result)

    SalixAgent.TerminalReply.settle(session, pending, result, events) ||
      SalixAgent.TerminalReply.settle_onboarding_async(session, pending, result, events) || events
  end

  defp prepare_async_tool_result_projection(
         _agent_id,
         _session_id,
         runtime_kind,
         _pending,
         result
       )
       when runtime_kind != :internal do
    {:ok, drop_tool_result_projection(result)}
  end

  defp prepare_async_tool_result_projection(agent_id, session_id, :internal, pending, result) do
    cond do
      valid_tool_result_projection?(result) ->
        {:ok, result}

      value(pending, "tool_name") == @reader_tool ->
        {:ok, drop_tool_result_projection(result)}

      direct_poll_owned?(:internal, pending) or external_callback_handoff?(result) ->
        {:ok, drop_tool_result_projection(result)}

      true ->
        with {:ok, session} <- InternalSessionStore.read(agent_id, session_id) do
          prepare_async_tool_result_projection(session, pending, result)
        end
    end
  end

  defp prepare_async_tool_result_projection(session, pending, result)
       when InternalSession.is_session(session) do
    cond do
      valid_tool_result_projection?(result) ->
        {:ok, result}

      value(pending, "tool_name") == @reader_tool ->
        {:ok, drop_tool_result_projection(result)}

      direct_poll_owned?(:internal, pending) or external_callback_handoff?(result) ->
        {:ok, drop_tool_result_projection(result)}

      true ->
        stored_at_ms = SystemsClock.system_time(:millisecond)

        events =
          AsyncToolResults.internal_events(
            pending,
            result,
            async_projection_event_opts(
              stored_at_ms,
              %{"result" => AsyncToolResults.stored_result(result)}
            )
          )
          |> internal_visible_reply_policy_events(session, result)

        envelope =
          internal_runtime_message_envelope(session, events, value(pending, "tool_call_id"))

        if encoded_bytes(envelope) > @tool_result_envelope_max_bytes do
          {:ok,
           result
           |> drop_tool_result_projection()
           |> Map.put(@tool_result_projection_key, %{
             "result_ref" => SalixStore.Ids.new_tool_result_ref(),
             "stored_at_ms" => stored_at_ms
           })}
        else
          {:ok, drop_tool_result_projection(result)}
        end
    end
  end

  defp committed_async_events(
         agent_id,
         session_id,
         runtime_kind,
         pending,
         committed,
         callback_handoff?
       ) do
    cond do
      callback_handoff? and direct_poll_owned?(runtime_kind, pending) ->
        {:ok, direct_poll_handoff_events(pending, committed)}

      callback_handoff? ->
        # Zero-wait tool admission makes even quick callback setup run behind
        # a process-local dependency token. Finishing that setup transfers
        # ownership; it is not the business tool's terminal completion.
        {:ok, callback_handoff_events(runtime_kind, pending, committed)}

      direct_poll_owned?(runtime_kind, pending) ->
        # A direct internal caller owns terminal observation through the exact
        # durable tool_call_id. Persist side effects and that terminal, but do
        # not create unsolicited model input or a visible-reply transition.
        {:ok, AsyncToolResults.internal_poll_events(pending, committed)}

      runtime_kind == :internal and value(pending, "tool_name") != @reader_tool and
          valid_tool_result_projection?(committed) ->
        with {:ok, session} <- InternalSessionStore.read(agent_id, session_id),
             {:ok, events} <-
               projected_internal_terminal_events(session, pending, committed) do
          {:ok, events}
        end

      true ->
        {:ok,
         runtime_kind
         |> async_events(pending, committed)
         |> visible_reply_policy_events(agent_id, session_id, runtime_kind, committed)}
    end
  end

  defp committed_internal_async_events(session, pending, committed, callback_handoff?) do
    cond do
      callback_handoff? and direct_poll_owned?(:internal, pending) ->
        {:ok, direct_poll_handoff_events(pending, committed)}

      callback_handoff? ->
        {:ok, callback_handoff_events(:internal, pending, committed)}

      direct_poll_owned?(:internal, pending) ->
        {:ok, AsyncToolResults.internal_poll_events(pending, committed)}

      value(pending, "tool_name") != @reader_tool and
          valid_tool_result_projection?(committed) ->
        projected_internal_terminal_events(session, pending, committed)

      true ->
        {:ok,
         :internal
         |> async_events(pending, committed)
         |> VisibleReplyPolicy.async_completion_events(session, committed)}
    end
  end

  defp projected_internal_terminal_events(session, pending, result) do
    with {:ok, projection} <- tool_result_projection(result),
         {:ok, candidate} <-
           ToolResultProjection.prepare(
             value(pending, "tool_name"),
             result,
             projection.result_ref
           ) do
      projected_result = ToolResultProjection.capsule_result(candidate)

      events =
        internal_projection_events(
          InternalSession.session_id(session),
          pending,
          projected_result,
          candidate,
          projection,
          true
        )
        |> internal_visible_reply_policy_events(session, result)

      envelope =
        internal_runtime_message_envelope(
          session,
          events,
          value(pending, "tool_call_id")
        )

      if encoded_bytes(envelope) <= @tool_result_envelope_max_bytes do
        {:ok, events}
      else
        {:error, :async_tool_result_projection_exceeds_budget}
      end
    end
  end

  defp recovered_internal_terminal_events(pending, result) do
    case tool_result_projection(result) do
      {:ok, projection} ->
        with {:ok, candidate} <-
               ToolResultProjection.prepare(
                 value(pending, "tool_name"),
                 result,
                 projection.result_ref
               ) do
          projected_result = ToolResultProjection.capsule_result(candidate)

          internal_projection_events(
            value(pending, "session_id"),
            pending,
            projected_result,
            candidate,
            projection,
            true
          )
        else
          _ -> AsyncToolResults.internal_events(pending, result)
        end

      :none ->
        AsyncToolResults.internal_events(pending, result)
    end
  end

  defp internal_projection_events(
         session_id,
         pending,
         projected_result,
         candidate,
         projection,
         stored?
       ) do
    stored_events =
      if stored? do
        [bind_stored_result_event(candidate, session_id, projection.stored_at_ms)]
      else
        []
      end

    result_payload =
      if stored? do
        ToolResultProjection.capsule(candidate)
      else
        %{"result" => AsyncToolResults.stored_result(projected_result)}
      end

    stored_events ++
      AsyncToolResults.internal_events(
        pending,
        projected_result,
        async_projection_event_opts(projection.stored_at_ms, result_payload)
      )
  end

  defp internal_visible_reply_policy_events(events, session, result) do
    VisibleReplyPolicy.async_completion_events(events, session, result)
  end

  defp internal_runtime_message_envelope(session, events, tool_call_id) do
    projected = InternalSession.apply_events(session, events)
    queue_limit = max(InternalSession.query(projected, :input_queue_length), 1)

    {materialize_events, _wake?, _hwm} =
      InternalSession.materialize_pending_input_events(projected, queue_limit)

    target_runtime_message_id = "tool-call-result:" <> to_string(tool_call_id)

    runtime_message =
      projected
      |> InternalSession.apply_events(drop_trailing_acks(materialize_events))
      |> Handover.context_where({:runtime_message_id, target_runtime_message_id})
      |> List.first()

    case runtime_message do
      %{} = message ->
        # ImageRefs.inline/2 removes this archive-only pointer immediately
        # before provider dispatch. Size the same final message list.
        [message |> Map.delete(:result_seq) |> Map.delete("result_seq")]

      _ ->
        # Some visible-reply phases intentionally suppress the internal
        # notification. With no provider-facing row, the exact envelope is
        # empty and there is nothing to spill.
        []
    end
  end

  # A trailing queue_ack changes only the queue, the result references and the
  # activity status, and the provider context reads none of them. Applying it
  # would prune references across the whole transcript for a sizing projection.
  defp drop_trailing_acks(events) do
    events
    |> Enum.reverse()
    |> Enum.drop_while(&(is_map(&1) and &1["type"] == "queue_ack"))
    |> Enum.reverse()
  end

  defp async_projection_event_opts(stored_at_ms, result_payload) do
    [
      completed_at_ms: stored_at_ms,
      created_at: div(stored_at_ms, 1_000),
      notification_result_payload: result_payload
    ]
  end

  defp bind_stored_result_event(candidate, session_id, stored_at_ms) do
    candidate
    |> ToolResultProjection.stored_event()
    |> Map.put("session_id", session_id)
    |> Map.put("stored_at_ms", stored_at_ms)
  end

  defp tool_result_projection(result) when is_map(result) do
    case result[@tool_result_projection_key] || result[:_tool_result_projection] do
      %{} = projection ->
        result_ref = projection["result_ref"] || projection[:result_ref]
        stored_at_ms = projection["stored_at_ms"] || projection[:stored_at_ms]

        if SalixStore.Ids.valid_tool_result_ref?(result_ref) and
             is_integer(stored_at_ms) and stored_at_ms >= 0 do
          {:ok, %{result_ref: result_ref, stored_at_ms: stored_at_ms}}
        else
          :none
        end

      _ ->
        :none
    end
  end

  defp tool_result_projection(_result), do: :none

  defp valid_tool_result_projection?(result),
    do: match?({:ok, _projection}, tool_result_projection(result))

  defp drop_tool_result_projection(result) when is_map(result) do
    result
    |> Map.delete(@tool_result_projection_key)
    |> Map.delete(:_tool_result_projection)
  end

  defp encoded_bytes(value), do: value |> Jason.encode!() |> byte_size()

  @doc false
  def callback_handoff_result?(result) when is_map(result),
    do: external_callback_handoff?(result)

  def callback_handoff_result?(_result), do: false

  def emit_async(agent_id, pending, result) do
    deferred = SalixAgent.Tools.deferred_tool_observations(result)
    if deferred != [], do: emit_result(result)

    unless Enum.any?(deferred, &(value(&1, "source_key") == pending.tool_call_id)) do
      attrs =
        pending
        |> Map.take([
          :session_id,
          :tool_call_id,
          :tool_name,
          :call_index,
          :started_at,
          :trace_ctx,
          :tenant_id,
          :group_id,
          :billing_context,
          :actor_type
        ])
        |> Map.merge(%{agent_id: agent_id, async: true})

      SalixAgent.ToolTelemetry.emit_tool_call(result, attrs)
    end
  end

  def emit_surface(agent_id, session_id, tool_call_id, result, meta) do
    attrs =
      %{
        agent_id: agent_id,
        session_id: session_id,
        tool_call_id: tool_call_id,
        tool_name: value(meta, "tool_name"),
        call_index: value(meta, "call_index"),
        started_at: value(meta, "started_at"),
        trace_ctx: value(meta, "trace_ctx"),
        tenant_id: value(meta, "tenant_id"),
        group_id: value(meta, "group_id"),
        billing_context: value(meta, "billing_context") || %{},
        actor_type: value(meta, "actor_type") || "tool",
        async: true
      }
      |> Map.reject(fn {_key, value} -> value in [nil, ""] end)

    SalixAgent.ToolTelemetry.emit_tool_call(result, attrs)
  end

  # The Session owner hands in its resident state, so a tool call does not
  # read the whole Session back (a full read hydrates every archived span
  # after the last compaction).
  defp session_context(_agent_id, _session_id, :internal, resident) when not is_nil(resident),
    do: {:ok, resident}

  defp session_context(agent_id, session_id, :internal, nil),
    do: InternalSessionStore.read(agent_id, session_id)

  defp tool_context(
         agent_id,
         session_id,
         runtime_kind,
         source_message_ids,
         acting,
         config,
         context
       ) do
    context_only = context_only_source_ids(context, source_message_ids)

    %{
      agent_id: agent_id,
      session_id: session_id,
      acting: acting,
      source_message_ids: source_message_ids,
      trusted_origins: trusted_origins(context, source_message_ids),
      context_only_source_message_ids: context_only,
      passive_source_message_ids:
        InternalSession.passive_source_ids(source_message_ids, context_only),
      triage_scopes:
        SalixAgent.OrganizationScopes.of(
          context,
          source_message_ids,
          "triage_investigation"
        ),
      organization_scopes: SalixAgent.OrganizationScopes.of(context, source_message_ids),
      tenant_id: config.tenant_id,
      group_id: config.group_id,
      skill_projection_revision: config.skill_projection_revision,
      plugin_projection: config.plugin_projection,
      plugin_projection_revision: config.plugin_projection_revision,
      role: config.role,
      runtime_kind: runtime_kind,
      tool_disclosure: config.tool_disclosure,
      defer_tool_observations: true,
      visible_reply_phase: visible_reply_phase(runtime_kind, context),
      visible_reply_guard: visible_reply_guard(runtime_kind, context)
    }
  end

  defp stamp_direct_poll_ownership(result, pending, :internal) do
    result =
      update_result_events(result, fn events ->
        events
        |> Enum.reject(&auto_wait_set?/1)
        |> Enum.map(fn
          %{"type" => "async_tool_call_started"} = event ->
            Map.put(event, "completion_owner", @direct_poll_owner)

          event ->
            event
        end)
      end)

    pending = Enum.map(pending, &Map.put(&1, :completion_owner, @direct_poll_owner))
    {result, pending}
  end

  @doc false
  # The Session events of a tool a direct caller ran outside the Session
  # (`SalixAgent.ExternalToolCall`), owned by that caller's poll as
  # `execute/8` owns its own: no auto wait, and a running call's terminal
  # never wakes the loop.
  def direct_poll_events(events) when is_list(events) do
    %{events: events}
    |> stamp_direct_poll_ownership([], :internal)
    |> elem(0)
    |> Map.fetch!(:events)
  end

  defp auto_wait_set?(%{"type" => "wait_set", "wait" => %{"source" => "auto_wait"}}), do: true
  defp auto_wait_set?(_event), do: false

  defp update_result_events(result, fun) do
    cond do
      is_list(result[:events]) -> Map.update!(result, :events, fun)
      is_list(result["events"]) -> Map.update!(result, "events", fun)
      true -> result
    end
  end

  # Who a call over these sources acts for before it names anyone: their one
  # person, `:unnamed` when several people wait, never the last one
  # (`SalixAgent.ToolCallProvenance.activation_acting/1`).
  defp activation_acting(context, source_message_ids),
    do:
      context
      |> trusted_origins(source_message_ids)
      |> SalixAgent.ToolCallProvenance.activation_acting()

  defp trusted_origins(context, source_message_ids)
       when InternalSession.is_session(context),
       do: InternalSession.query(context, :current_turn_trusted_origins, source_message_ids)

  defp trusted_origins(context, source_message_ids) do
    active = context_value(context, :active_external_trusted_origins) || %{}
    active_origins = Enum.map(source_message_ids, &Map.get(active, &1)) |> Enum.filter(&is_map/1)

    messages =
      case context_value(context, :input_messages) do
        inputs when is_list(inputs) ->
          inputs

        _ ->
          last_ack = context_value(context, :last_ack_message_id) || 0

          context
          |> context_value(:messages)
          |> List.wrap()
          |> Enum.filter(&((value(&1, "id") || 0) > last_ack))
      end

    (active_origins ++
       Enum.flat_map(
         messages,
         &SalixAgent.ToolCallProvenance.message_origins(&1, source_message_ids)
       ))
    |> Enum.uniq()
  end

  # Staged `no_wake` context names no requester (`SalixAgent.Tools.GroupSearch`).
  # Only a resident session can tell; any other context names none.
  defp context_only_source_ids(context, [_ | _] = source_message_ids)
       when InternalSession.is_session(context),
       do: InternalSession.query(context, :context_only_source_ids, source_message_ids)

  defp context_only_source_ids(_context, _source_message_ids), do: []

  defp destination(context) when is_map(context) do
    thread = Enum.find_value(@thread_keys, &present_value(context[&1]))
    {Map.take(context, @destination_keys), thread}
  end

  defp destination(_context), do: nil

  defp present_value(value) when value in [nil, ""], do: nil
  defp present_value(value), do: value

  # Where a send without a destination goes for such a call: the origin of
  # its reply sources when they all name one destination (provider, connect,
  # chat or channel, thread; never the sender), else none, and the caller
  # names one. Never the bound person's origin.
  defp reply_origin(origins) do
    origins = origins |> List.wrap() |> Enum.filter(&is_map/1)

    destinations =
      origins
      |> Enum.map(fn origin ->
        context = origin["provider_context"] || %{}
        {origin["provider"], destination(context)}
      end)
      |> Enum.uniq()

    case destinations do
      [_one] -> List.last(origins)
      _none_or_many -> nil
    end
  end

  # The person a call acts for, bound apart from the sources that place its
  # replies: `acting` is the signed requester (`{:person, origin, source}`) or
  # nobody. `source_message_ids` keep the call's own sources for replies, and
  # `reply_origin` their single destination.
  @doc false
  def bind_requester(ctx, ids, %{} = origin) do
    source = List.last(normalize_source_ids(ids)) || origin["source_message_id"]
    bind_requester(ctx, ids, SalixAgent.ToolCallProvenance.act_for(%{}, origin, source).acting)
  end

  def bind_requester(ctx, ids, nil), do: bind_requester(ctx, ids, :none)

  def bind_requester(ctx, ids, acting) do
    ctx
    |> Map.put(:requester_source_message_ids, normalize_source_ids(ids))
    |> Map.put(:reply_origin, reply_origin(Map.get(ctx, :trusted_origins)))
    |> SalixAgent.ToolCallProvenance.put_acting(acting)
  end

  defp visible_reply_phase(:internal, context),
    do: InternalSession.visible_reply_phase(context)

  defp visible_reply_phase(_runtime_kind, _context), do: :clean

  defp visible_reply_guard(:internal, context),
    do: InternalSession.visible_reply_guard(context)

  defp visible_reply_guard(_runtime_kind, _context), do: :clean

  defp validate_result(result),
    do: SalixAgent.ToolSideEffects.validate_events(result[:events] || result["events"] || [])

  defp async_events(:internal, pending, result),
    do: SalixAgent.AsyncToolResults.internal_events(pending, result)

  # A process-local start or an external-callback handoff is not a visible
  # response. Resolve only alongside the durable terminal transition, across
  # live completion, surface completion, and crash recovery.
  defp maybe_append_provider_reply_resolution(
         events,
         :internal,
         pending,
         result,
         false
       ) do
    result =
      if value(result, "status") in [nil, ""] do
        Map.put(result, :status, SalixAgent.AsyncToolResults.status(result))
      else
        result
      end

    session_id = value(pending, "session_id")

    # A card is admitted while its person's entry is still open, so it goes first.
    events ++
      ProviderReplyObligation.card_obligation_events(session_id, result, pending) ++
      ProviderReplyObligation.resolution_events(session_id, result, pending)
  end

  defp maybe_append_provider_reply_resolution(events, _runtime, _pending, _result, _handoff),
    do: events

  defp direct_poll_owned?(:internal, pending),
    do: value(pending, "completion_owner") == @direct_poll_owner

  defp direct_poll_owned?(_runtime_kind, _pending), do: false

  defp external_callback_handoff?(result) when is_map(result) do
    value(result, "status") == "async_running" and
      Enum.any?(result[:events] || result["events"] || [], fn
        %{"type" => "async_tool_call_started"} -> true
        _event -> false
      end)
  end

  defp callback_handoff_events(runtime_kind, pending, result) do
    side_effects =
      Enum.map(result[:events] || result["events"] || [], fn
        %{"type" => "async_tool_call_started"} = event ->
          SalixAgent.ToolCallProvenance.inherit(event, pending)

        %{"type" => "wait_set", "wait" => wait} = event when is_map(wait) ->
          Map.put(event, "wait", SalixAgent.ToolCallProvenance.inherit(wait, pending))

        event ->
          event
      end)

    notification = callback_handoff_notification(runtime_kind, pending, result)

    side_effects ++ [notification]
  end

  defp direct_poll_handoff_events(pending, result) do
    Enum.map(result[:events] || result["events"] || [], fn
      %{"type" => "async_tool_call_started"} = event ->
        event
        |> Map.put("completion_owner", value(pending, "completion_owner"))
        |> SalixAgent.ToolCallProvenance.inherit(pending)

      %{"type" => "wait_set", "wait" => wait} = event when is_map(wait) ->
        Map.put(event, "wait", SalixAgent.ToolCallProvenance.inherit(wait, pending))

      event ->
        event
    end)
  end

  defp callback_handoff_notification(runtime_kind, pending, result) do
    session_id = value(pending, "session_id")
    tool_call_id = value(pending, "tool_call_id")
    tool_name = value(pending, "tool_name") || value(result, "name")
    runtime_message_id = "tool-call-handoff:" <> tool_call_id

    content =
      %{
        "type" => "tool_call_handoff",
        "tool_call_id" => tool_call_id,
        "tool_name" => tool_name,
        "status" => "running",
        "summary" => "tool setup completed and is awaiting external completion",
        "message" =>
          "tool setup completed after returning early; use the included result and wait for the external callback before treating the call as complete"
      }
      |> Map.merge(
        result
        |> SalixAgent.AsyncToolResults.stored_result()
        |> SalixAgent.AsyncToolResults.notification_result_payload()
      )
      |> Jason.encode!()

    case runtime_kind do
      :internal ->
        %{
          "type" => "queue_append",
          "session_id" => session_id,
          "kind" => "runtime_message",
          "dedupe_key" => runtime_message_id,
          "wake" => true,
          "created_at" => SystemsClock.system_time(:second),
          "payload" =>
            %{
              "runtime_message_id" => runtime_message_id,
              "type" => "tool_call_handoff",
              "summary" => "tool #{tool_name || "tool"} is awaiting external completion",
              "content" => content,
              "source_tool_call_id" => tool_call_id
            }
            |> SalixAgent.ToolCallProvenance.inherit(pending)
        }
    end
  end

  defp visible_reply_policy_events(events, agent_id, session_id, :internal, result) do
    case InternalSessionStore.with_session(agent_id, session_id, fn session ->
           {:ok, VisibleReplyPolicy.async_completion_events(events, session, result)}
         end) do
      {:ok, events} -> events
      {:error, _reason} -> Enum.reject(events, &runtime_notification?/1)
    end
  end

  defp runtime_notification?(%{"type" => "queue_append", "kind" => "runtime_message"}),
    do: true

  defp runtime_notification?(_event), do: false

  defp operation_source(:internal, suffix), do: suffix

  defp normalize_surface_result(result, tool_call_id, meta) do
    result = Map.delete(result, :__struct__)
    tool_name = value(meta, "tool_name") || value(result, "name")

    result
    |> Map.put(:id, tool_call_id)
    |> maybe_put_tool_name(tool_name)
  end

  defp maybe_put_tool_name(result, tool_name) when is_binary(tool_name) and tool_name != "" do
    result |> Map.put_new(:name, tool_name) |> Map.put_new("name", tool_name)
  end

  defp maybe_put_tool_name(result, _tool_name), do: result

  defp drop_policy_transition_fields(result) when is_map(result),
    do: result |> Map.delete(:repair_outcome) |> Map.delete("repair_outcome")

  defp context_value(context, key) when InternalSession.is_session(context),
    do: InternalSession.get(context, key)

  defp context_value(context, key) when is_map(context),
    do: Map.get(context, key) || Map.get(context, to_string(key))

  defp value(map, key) when is_map(map),
    do: Map.get(map, key) || Map.get(map, String.to_atom(key))

  defp value(_map, _key), do: nil

  defp normalize_source_ids(ids),
    do: ids |> List.wrap() |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.uniq()

  defp random_id, do: SystemsRuntime.Proc.random_bytes(12) |> Base.encode16(case: :lower)
end
