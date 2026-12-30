defmodule SalixAgent.ExternalToolCall do
  @moduledoc """
  One tool an external runtime (a CMFT machine, through `CommaWeb.StationMcp`)
  calls in its agent's Session, run in the caller's process as
  `SalixAgent.StationToolCalls` runs a station's call: through
  `SalixAgent.SessionToolDispatch` (the authorization boundary a round uses,
  with the agent's own Tool Disclosure), its workspace writes committed as a
  round commits them (`SalixAgent.WorkspaceEvents`). The Session's actor is
  not involved and the Session is not read for an input whose provenance the
  caller already has.

  The tool context is the one `SalixAgent.SessionToolExecution` builds for the
  Session's own tool calls. Its provenance comes from the inputs a call names,
  resolved in this order (`resolve_origins/4`):

    1. the trusted origins the caller carries for them: the input its
       dispatch token signs (`CommaWeb.CmftMcpToken`, claim `origin`);
    2. the provenance kept with each input's dedupe row
       (`SalixAgent.InternalSessionStore.PG.load_dedupe_provenance/3`): one
       primary-key read for the inputs of a batch the token does not carry;
    3. for an input accepted before its row kept provenance, the Session's
       current-turn origins (`SalixAgent.session_context/4`).

  An id that names no input of this Session has no origin, and no Session is
  read for it; nor for an input whose role is not `user` (the Session gives
  such an input no origin). A read that fails ends the call before the tool
  runs: a missing origin could drop a meeting or Triage scope. A call whose
  `_meta` names no input answers the one its token signs. The person a tool acts for comes only from
  `requester_source_message_ids` (the ids the caller's token signs; none
  means no person); the other ids place replies (`reply_origin`), give
  Task-delegated grants and the `meeting_preparation`/`triage_investigation`
  organization scopes, as for a Session tool call.

  A direct capability call (`oauth.request_authorization`,
  `permission.request`, `location.request`, `runtime.auth`) first commits its
  direct-poll-owned record on the Session's owner, as a Session tool call
  admits it, so the request a callback completes always finds it. A tool
  whose result names Session state (an external-callback handoff, its wait,
  an admitted call's terminal) gets it committed on the Session's owner
  (`SalixAgent.AgentActor.commit_external_tool_events/4`), owned by the
  caller's direct poll as a Session tool call's is: the cloud loop is never
  woken for it.

  Static agent/group base inputs (`round_group`, `group_flags`, `mcp_snapshot`,
  and non-Worker `im_snapshot`) for `runtime_session_config/3` are cached
  node-locally in `SalixAgent.ExternalToolConfigCache` with a bounded 15-second
  TTL measured from build start. `plugin_projection` is not cached in
  `ExternalToolConfigCache` and is always read live from
  `Salix.Control.PluginCatalogCache` (immediate local invalidation,
  restart-safe, and a 60-second fallback ceiling if a cross-node invalidation
  multicall is missed). Local agent mutations invalidate immediately; non-plugin
  cross-node Group, IM, or MCP changes converge within at most 15 seconds. Tool
  Disclosure is always materialized live per request with real `session_id`,
  `disabled_tools`, `inspector_policy`, `trusted_origins`, and Task-delegated
  grants.
  """

  require Logger

  alias SalixAgent.{SessionToolDispatch, SessionToolExecution}
  alias SalixAgent.InternalSessionStore.PG

  @operation_source "cmft-mcp"
  @meeting_preparation_source_tools ~w(
    meeting.preparation.read_recipient
    meeting.preparation.read_shared_source
  )

  @type origins :: %{String.t() => map()}

  @doc """
  Runs `tool_name` with `args` as `agent_id` in `session_id`.

  Options:

    * `:role` - the agent's role (required);
    * `:source_message_ids` - the inputs the call answers (reply placement,
      grants); with none, the requester ids, else the Session's current turn;
    * `:requester_source_message_ids` - the inputs whose sender the tool acts
      for (required; `[]` acts for nobody);
    * `:origins` - trusted origins the caller already holds, by source id;
    * `:platform` - the Session's platform;
    * `:config` - a runtime session configuration the caller already built
      with `runtime_session_config/3` for the same provenance.

  `{:ok, result}` with the settled tool result (`content`, `error`, ...), or
  `{:error, reason}` when the call did not run or its effects were not kept.
  """
  @spec execute(String.t(), String.t(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def execute(agent_id, session_id, tool_name, args, opts)
      when is_binary(agent_id) and is_binary(session_id) and is_binary(tool_name) and
             is_map(args) and is_list(opts) do
    started = SystemsClock.monotonic_time()
    result = run(agent_id, session_id, tool_name, args, opts)

    Salix.Telemetry.emit_operation(
      "salix_agent",
      "cmft_mcp_tool_call",
      "bft",
      outcome(result),
      SystemsClock.monotonic_time() - started
    )

    result
  end

  defp run(agent_id, session_id, tool_name, args, opts) do
    requester = normalize_ids(Keyword.fetch!(opts, :requester_source_message_ids))
    role = Keyword.fetch!(opts, :role)
    inline = Keyword.get(opts, :origins) || %{}

    with :ok <- SalixAgent.Control.ensure_not_stopped(agent_id),
         {:ok, provenance} <-
           provenance(
             agent_id,
             session_id,
             Keyword.get(opts, :source_message_ids),
             requester,
             inline
           ),
         {:ok, config} <-
           config(agent_id, role, session_id, provenance, Keyword.get(opts, :platform), opts) do
      call = %{id: "http-tool:" <> random_id(), name: tool_name, args: args}
      show_step(agent_id, session_id, call)

      ctx =
        agent_id
        |> tool_context(session_id, provenance, config, opts)
        |> SessionToolExecution.bind_requester(requester, provenance.requester_acting)

      with {:ok, admission} <- admit(agent_id, session_id, call, ctx),
           [result] <- SessionToolDispatch.execute([call], ctx),
           {result, store?} = close(result, admission),
           :ok <- settle_owed_sources(agent_id, session_id, call, result, requester),
           :ok <- SalixAgent.ToolSideEffects.validate_events(events(result)),
           {:ok, result} <-
             SalixAgent.WorkspaceEvents.commit_result(
               agent_id,
               session_id,
               result,
               if(store?,
                 do: SalixAgent.AsyncToolResults.operation_source(:internal),
                 else: @operation_source
               ),
               store_result: store?
             ),
           {:ok, stored_events, inject_ref} <-
             meeting_prep_source_ref(tool_name, session_id, result),
           :ok <- commit_session_events(agent_id, session_id, events(result) ++ stored_events) do
        result = apply_source_ref(result, inject_ref)
        SalixAgent.Tools.emit_deferred_tool_observations([result])
        result = SalixAgent.Tools.strip_deferred_tool_observations(result)
        {:ok, maybe_materialize_mcp_images(tool_name, result, ctx, opts)}
      else
        {:error, _} = error -> error
        other -> {:error, {:tool_dispatch, other}}
      end
    end
  end

  # The call is the step the Session's external turn runs now: its progress
  # surfaces (a Feishu or Lark progress card, Comma clients) name it before
  # it runs. Only the arguments that word a step leave this process. Best
  # effort and bounded: a lost step changes nothing the call does.
  @step_args ~w(description query urls path title)
  @step_timeout_ms 1_000

  defp show_step(agent_id, session_id, call) do
    step = %{call | args: Map.take(call.args, @step_args)}

    _ =
      SalixAgent.AgentActor.external_tool_step(agent_id, session_id, step,
        timeout: @step_timeout_ms
      )

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc """
  The runtime session configuration (`SalixAgent.RoundConfig`) of `agent_id`
  for a Session context of `source_message_ids` and their `origins`: its Tool
  Disclosure and plugin projection. Built from the agent and its Group alone;
  the Session is not read, prompt/skill artifacts are skipped, and static
  agent/group base inputs are shared through `SalixAgent.ExternalToolConfigCache`.
  """
  @spec runtime_session_config(String.t(), String.t() | nil, map()) ::
          {:ok, map()} | {:error, term()}
  def runtime_session_config(agent_id, role, session_context)
      when is_binary(agent_id) and is_map(session_context) do
    {provided_control, clean_context} = Map.pop(session_context, :control_record)

    with {:ok, control_record} <- resolve_live_control(agent_id, provided_control),
         {:ok, base_snapshot} <-
           SalixAgent.ExternalToolConfigCache.get_or_build(
             agent_id,
             role,
             control_record,
             fn ->
               SalixAgent.RoundConfig.build_external_base_snapshot(
                 agent_id,
                 role,
                 control_record
               )
             end
           ) do
      SalixAgent.RoundConfig.build_runtime_session_config(agent_id, role, %{
        platform: clean_context[:platform],
        session_context: clean_context,
        runtime_kind: :internal,
        include_prompt_artifacts?: false,
        control_record: control_record,
        base_snapshot: base_snapshot
      })
    end
  end

  defp resolve_live_control(_agent_id, %{} = control_record), do: {:ok, control_record}
  defp resolve_live_control(agent_id, _), do: SalixAgent.AgentRuntimeConfig.resolve(agent_id)

  @doc """
  The trusted origins of `source_message_ids` in this Session, by id, in the
  order of the module doc: `inline`, then each input's dedupe provenance,
  then, for an input whose row predates it, the Session's current turn.
  `{:ok, origins, info}`: `info.inputs` lists the ids that name an input of
  this Session, `info.session_read` whether the Session was read. An id with
  no dedupe row names no input and reads nothing more. A failed read is
  `{:error, reason}`: the caller acts on no partial provenance.
  """
  @spec resolve_origins(String.t(), String.t(), [String.t()], origins()) ::
          {:ok, origins(), %{inputs: [String.t()], session_read: boolean()}}
          | {:error, term()}
  def resolve_origins(agent_id, session_id, source_message_ids, inline \\ %{}) do
    ids = normalize_ids(source_message_ids)
    {known, rest} = Enum.split_with(ids, &is_map(inline[&1]))
    origins = Map.new(known, &{&1, inline[&1]})

    with {:ok, stored} <- dedupe_provenance(agent_id, session_id, rest) do
      {origins, missing} =
        Enum.reduce(rest, {origins, []}, fn id, {acc, missing} ->
          case Map.fetch(stored, id) do
            # An input that is not a person's or an agent's message (role
            # other than `user`) has no origin, as the Session gives it none.
            {:ok, %{"origin" => %{} = origin} = kept}
            when not is_map_key(kept, "role") or :erlang.map_get("role", kept) == "user" ->
              {Map.put(acc, id, origin), missing}

            {:ok, %{}} ->
              {acc, missing}

            {:ok, nil} ->
              {acc, [id | missing]}

            :error ->
              {acc, missing}
          end
        end)

      missing = Enum.reverse(missing)

      with {:ok, fallback} <- session_origins(agent_id, session_id, missing) do
        inputs = Enum.filter(ids, &(&1 in known or Map.has_key?(stored, &1)))

        resolved =
          Map.new(Map.merge(origins, fallback), fn {id, origin} ->
            {id, delivery_origin(id, origin)}
          end)

        {:ok, resolved, %{inputs: inputs, session_read: missing != []}}
      end
    end
  end

  # The signed token keeps the original source ID in its origin. After verification,
  # align the server-side origin with the delivery that carried it.
  defp delivery_origin(id, %{"source_message_id" => original} = origin)
       when is_binary(original) and original != "" do
    if String.starts_with?(id, original <> ":redelivery:"),
      do: Map.put(origin, "source_message_id", id),
      else: origin
  end

  defp delivery_origin(_id, origin), do: origin

  defp dedupe_provenance(agent_id, session_id, ids) do
    case PG.load_dedupe_provenance(agent_id, session_id, ids) do
      {:ok, _rows} = ok -> ok
      {:error, reason} -> {:error, {:provenance_unavailable, reason}}
    end
  end

  # Inputs accepted before their dedupe rows kept provenance: their
  # current-turn origins, as the Session's tool calls read them, from one
  # read of the Session, each matched by the kernel to its own input (an
  # origin need not name its input).
  defp session_origins(_agent_id, _session_id, []), do: {:ok, %{}}

  defp session_origins(agent_id, session_id, ids) do
    case SalixAgent.InternalSessionStore.with_session(agent_id, session_id, fn session ->
           {:ok,
            Enum.reduce(ids, %{}, fn id, acc ->
              case SalixAgent.InternalSession.current_turn_trusted_origins(session, [id]) do
                [origin | _] when is_map(origin) -> Map.put(acc, id, origin)
                _none -> acc
              end
            end)}
         end) do
      {:ok, origins} -> {:ok, origins}
      {:error, reason} -> {:error, {:provenance_unavailable, reason}}
    end
  rescue
    error -> {:error, {:provenance_unavailable, error}}
  catch
    :exit, reason -> {:error, {:provenance_unavailable, reason}}
  end

  defp session_context(agent_id, session_id, ids) do
    case SalixAgent.session_context(agent_id, session_id, ids, timeout: 5_000) do
      {:ok, _context, _origins} = ok -> ok
      {:error, reason} -> {:error, {:provenance_unavailable, reason}}
      other -> {:error, {:provenance_unavailable, other}}
    end
  rescue
    error -> {:error, {:provenance_unavailable, error}}
  catch
    :exit, reason -> {:error, {:provenance_unavailable, reason}}
  end

  # The inputs a call answers and the person it acts for, with their origins.
  # A call that names none answers the input its token signs (`requester`);
  # a batch names all of its inputs in `_meta`.
  defp provenance(agent_id, session_id, source_message_ids, requester, inline) do
    source_message_ids =
      case normalize_ids(source_message_ids) do
        [] -> requester
        ids -> ids
      end

    if source_message_ids == [] do
      current_turn(agent_id, session_id)
    else
      ids = Enum.uniq(source_message_ids ++ requester)

      with {:ok, origins, info} <- resolve_origins(agent_id, session_id, ids, inline) do
        origins = backfill_origin_source_ids(origins)

        {:ok,
         %{
           source_message_ids: source_message_ids,
           trusted_origins: present(source_message_ids, origins),
           requester_acting:
             requester
             |> present(origins)
             |> SalixAgent.ToolCallProvenance.activation_acting(),
           inputs: info.inputs
         }}
      end
    end
  end

  # A call that names no input and binds none (a station call without a
  # token): the Session's current turn answers it, as a Session tool call.
  defp current_turn(agent_id, session_id) do
    with {:ok, context, _origins} <- session_context(agent_id, session_id, []) do
      ids = normalize_ids(context[:source_message_ids])

      {:ok,
       %{
         source_message_ids: ids,
         trusted_origins: List.wrap(context[:trusted_origins]),
         requester_acting: :none,
         inputs: ids
       }}
    end
  end

  defp present(ids, origins), do: ids |> Enum.map(&origins[&1]) |> Enum.filter(&is_map/1)

  defp backfill_origin_source_ids(origins) do
    Map.new(origins, fn
      {id, %{} = origin} ->
        if is_binary(origin["source_message_id"]) and
             String.trim(origin["source_message_id"]) != "" do
          {id, origin}
        else
          {id, Map.put(origin, "source_message_id", id)}
        end

      pair ->
        pair
    end)
  end

  defp config(agent_id, role, session_id, provenance, platform, opts) do
    case Keyword.get(opts, :config) do
      %{tool_disclosure: _} = config ->
        {:ok, config}

      _ ->
        runtime_session_config(agent_id, role, %{
          session_id: session_id,
          platform: platform,
          source_message_ids: provenance.source_message_ids,
          trusted_origins: provenance.trusted_origins
        })
    end
  end

  # `SalixAgent.SessionToolExecution`'s tool context for the Session's own
  # tool calls, from the resolved provenance instead of the Session. Every
  # input of a CMFT Session is staged `no_wake` (the cloud loop never runs
  # it), so the inputs a call names are its context-only sources, as a
  # Session tool call counts them while they are its current turn.
  defp tool_context(agent_id, session_id, provenance, config, opts) do
    ids = provenance.source_message_ids
    origins = provenance.trusted_origins
    admitted = Enum.filter(ids, &(&1 in provenance.inputs))

    %{
      agent_id: agent_id,
      session_id: session_id,
      # Who the call acts for is bound below (`SessionToolExecution.bind_requester/3`).
      acting: :none,
      source_message_ids: ids,
      trusted_origins: origins,
      context_only_source_message_ids: admitted,
      admitted_source_message_ids: admitted,
      triage_scopes: organization_scopes(origins, "triage_investigation"),
      organization_scopes: organization_scopes(origins, "meeting_preparation"),
      tenant_id: config.tenant_id,
      group_id: config.group_id,
      skill_projection_revision: config[:skill_projection_revision],
      plugin_projection: config[:plugin_projection],
      plugin_projection_revision: config[:plugin_projection_revision],
      role: config.role,
      runtime_kind: :internal,
      tool_disclosure: config.tool_disclosure,
      defer_tool_observations: true,
      model_supports_images: true,
      disable_vision_describer: true,
      visible_reply_phase: :clean,
      visible_reply_guard: :clean
    }
    |> SalixAgent.RoundConfig.put_activation_target_widget_ids(
      %{trusted_origins: origins},
      ids,
      role: config.role
    )
    |> then(fn ctx ->
      if Keyword.get(opts, :source_message_ids_truncated, false),
        do: Map.put(ctx, :source_message_ids_truncated, true),
        else: ctx
    end)
  end

  defp maybe_materialize_mcp_images(tool_name, result, ctx, opts) do
    if Keyword.get(opts, :materialize_mcp_images, false) and not failed_result?(result) do
      content = Map.get(result, :content) || Map.get(result, "content")

      case SalixAgent.ImageRefs.resolve_mcp_content(tool_name, content, ctx) do
        {:ok, mcp_content} -> Map.put(result, :mcp_content, mcp_content)
        :no_images -> result
      end
    else
      result
    end
  end

  defp meeting_prep_source_ref(tool_name, session_id, result)
       when tool_name in @meeting_preparation_source_tools do
    if failed_result?(result) do
      {:ok, [], nil}
    else
      content = Map.get(result, :content) || Map.get(result, "content")
      max_bytes = SalixAgent.PersonalPreparationReview.max_evidence_bytes()

      with true <- SalixStore.Ids.valid_session_id?(session_id),
           true <- is_binary(content),
           {:ok, %{} = decoded} <- Jason.decode(content),
           result_ref = SalixStore.Ids.new_tool_result_ref(),
           {:ok, candidate} <-
             SalixAgent.ToolResultProjection.prepare(tool_name, result, result_ref) do
        within_budget? =
          byte_size(candidate.result_json) <= max_bytes and
            (is_list(decoded["messages"]) or
               SalixAgent.PersonalPreparationReview.evidence_bytes(tool_name, content) <=
                 max_bytes)

        if within_budget? do
          stored_event =
            candidate
            |> SalixAgent.ToolResultProjection.stored_event()
            |> Map.put("session_id", session_id)
            |> Map.put("stored_at_ms", SystemsClock.system_time(:millisecond))

          {:ok, [stored_event], {decoded, content, result_ref}}
        else
          {:error,
           {:bad_request,
            "Meeting preparation source exceeds the #{max_bytes}-byte evidence review limit; narrow the read range or fetch a smaller page."}}
        end
      else
        _ -> {:error, :meeting_preparation_source_unavailable}
      end
    end
  end

  defp meeting_prep_source_ref(_tool_name, _session_id, _result), do: {:ok, [], nil}

  defp apply_source_ref(result, nil), do: result

  defp apply_source_ref(result, {decoded, original_content, result_ref}) do
    updated_content = decoded |> Map.put("tool_call_id", result_ref) |> Jason.encode!()

    result
    |> put_result_field(:content, updated_content)
    |> then(fn updated ->
      if (Map.get(updated, :output) || Map.get(updated, "output")) == original_content do
        put_result_field(updated, :output, updated_content)
      else
        updated
      end
    end)
  end

  defp put_result_field(result, key, value) do
    cond do
      Map.has_key?(result, key) -> Map.put(result, key, value)
      Map.has_key?(result, Atom.to_string(key)) -> Map.put(result, Atom.to_string(key), value)
      true -> Map.put(result, key, value)
    end
  end

  defp failed_result?(result) do
    Map.get(result, :error) in [true, "true"] or
      Map.get(result, "error") in [true, "true"] or
      Map.get(result, :status) == "guidance" or
      Map.get(result, "status") == "guidance"
  end

  @doc """
  `origin` with the person's message text it carries (`source_text`, which
  only reads the person's words, such as the computer a Task names) cut to
  its first `max_bytes` on a character boundary. Every other field, the ones
  provenance and authorization read, is kept whole. Only an input whose whole
  origin exceeds a dedupe row's 256 KiB is kept this way, so it keeps its
  identity and reply place.
  """
  @spec compact_origin(map(), non_neg_integer()) :: map()
  def compact_origin(%{"source_text" => text} = origin, max_bytes)
      when is_binary(text) and byte_size(text) > max_bytes,
      do: Map.put(origin, "source_text", utf8_prefix(binary_part(text, 0, max_bytes)))

  def compact_origin(origin, _max_bytes), do: origin

  defp utf8_prefix(binary) do
    if String.valid?(binary),
      do: binary,
      else: utf8_prefix(binary_part(binary, 0, byte_size(binary) - 1))
  end

  @doc """
  The organization scopes of `kind` (`meeting_preparation`,
  `triage_investigation`) on `origins`: the sealed scope of each origin whose
  `authority` says a person or an assigned agent commanded it, as
  `SalixAgent.OrganizationScopes` reads them from a Session's inputs.
  """
  @spec organization_scopes([map()], String.t()) :: [map()]
  def organization_scopes(origins, kind) when is_binary(kind) do
    origins
    |> List.wrap()
    |> Enum.flat_map(fn origin ->
      with %{} <- origin,
           %{} = authority <- origin["authority"],
           "command" <- authority["integrity"],
           %{} = scope <- origin[kind] do
        [scope]
      else
        _ -> []
      end
    end)
    |> Enum.uniq()
  end

  # A direct capability call (`oauth.request_authorization`,
  # `permission.request`, ...) gets its durable, direct-poll-owned record in
  # the Session before it creates the request a callback completes, as a
  # Session tool call admits it (`SalixAgent.SessionToolExecution`): a
  # caller that dies after the request was made leaves a call the callback
  # or a poll still finds. Nothing runs when the record is not kept.
  defp admit(agent_id, session_id, call, ctx) do
    case SessionToolExecution.plan_direct_capability(call, ctx) do
      {:ok, events, admission} ->
        case SalixAgent.AgentActor.commit_external_tool_events(agent_id, session_id, events,
               timeout: 10_000
             ) do
          {:ok, _} -> {:ok, admission}
          {:error, _} = error -> error
        end

      :none ->
        {:ok, nil}
    end
  end

  defp close(result, nil), do: {result, false}

  defp close(result, admission),
    do: SessionToolExecution.close_direct_capability(result, admission)

  # Session state a tool result names (an external-callback handoff and its
  # wait, an admitted call's terminal), owned by the caller's direct poll:
  # committed on the Session owner.
  defp commit_session_events(_agent_id, _session_id, []), do: :ok

  defp commit_session_events(agent_id, session_id, events) do
    case SessionToolExecution.direct_poll_events(events) do
      [] ->
        :ok

      events ->
        case SalixAgent.AgentActor.commit_external_tool_events(agent_id, session_id, events,
               timeout: 10_000
             ) do
          {:ok, _} ->
            :ok

          {:error, reason} = error ->
            Logger.warning("cmft mcp tool call: session events not committed",
              agent_id: agent_id,
              session_id: session_id,
              reason: inspect(reason)
            )

            error
        end
    end
  end

  # A CMFT Session stages every input `no_wake`, so it holds no cloud ledger
  # entry a send could answer: egress facts settle the owner-local external
  # turn ledger (`SalixAgent.ExternalTurnSources`) before `events/1` filters
  # them out so they are still not committed into the Session.
  defp settle_owed_sources(agent_id, session_id, call, result, requester) do
    raw_events = result[:events] || result["events"] || []

    outcome_events =
      Enum.filter(raw_events, &settlement_event?/1) ++
        handoff_resolution_events(session_id, call, result)

    if outcome_events != [] do
      _ =
        SalixAgent.AgentActor.settle_external_sources(
          agent_id,
          session_id,
          outcome_events,
          requester,
          timeout: @step_timeout_ms
        )
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp handoff_resolution_events(session_id, call, result) do
    {resolutions, _cards} =
      SalixAgent.InternalSession.result_obligation_events(session_id, result, call)

    Enum.filter(resolutions, &handed_off?/1)
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  defp settlement_event?(event), do: egress?(event) or handed_off?(event)

  defp handed_off?(%{"type" => "provider_reply_obligation_resolved", "handed_off" => true}),
    do: true

  defp handed_off?(_event), do: false

  defp events(result),
    do: Enum.reject(result[:events] || result["events"] || [], &egress?/1)

  defp egress?(%{"type" => "provider_reply_obligation_resolved", "egress" => %{}}), do: true
  defp egress?(_event), do: false

  defp outcome({:ok, result}) do
    if result[:error] == true or result["error"] == true, do: "error", else: "ok"
  end

  defp outcome({:error, _}), do: "failed"

  defp normalize_ids(ids),
    do: ids |> List.wrap() |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.uniq()

  defp random_id, do: SystemsRuntime.Proc.random_bytes(12) |> Base.encode16(case: :lower)
end
