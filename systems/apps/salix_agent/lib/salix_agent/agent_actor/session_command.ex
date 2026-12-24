defmodule SalixAgent.AgentActor.SessionCommand do
  @moduledoc """
  Session tool and consultation commands, routed to the Session's owner.
  """

  alias SalixAgent.{Control, InternalSessionFleet, MemoryConsultationRuntime}
  alias SalixAgent.AgentActor.SessionDelivery

  def execute_session_tool(agent_id, session_id, tool_name, attrs, opts \\ [])
      when is_binary(agent_id) and is_binary(session_id) and is_binary(tool_name) and
             is_map(attrs) do
    with :ok <- Control.ensure_not_stopped(agent_id) do
      InternalSessionFleet.execute_tool(agent_id, session_id, tool_name, attrs, opts)
    end
  end

  @doc "Session events of a tool run outside the Session, committed on its owner (`AgentActor`)."
  def commit_external_tool_events(agent_id, session_id, events, opts)
      when is_binary(agent_id) and is_binary(session_id) and is_list(events) and is_list(opts) do
    with :ok <- Control.ensure_not_stopped(agent_id) do
      InternalSessionFleet.commit_external_tool_events(agent_id, session_id, events, opts)
    end
  end

  @doc """
  An external runtime's turn usage report (CMFT station): archived at this
  external-runtime seam as the turn's provider-response boundary.
  """
  def record_external_usage(agent_id, session_id, usage)
      when is_binary(agent_id) and is_map(usage) do
    _ = SalixAgent.EventArchive.Emit.external_usage(agent_id, session_id, usage)
    :ok
  end

  @doc """
  An external runtime reads a file the agent can see (CMFT `cft_vfs_read`):
  any `SalixAgent.FileBackend` path (workspace files and inbound attachments,
  `/org/`, `/drive/`, `/.runtime/`), within the agent's inspector policy and
  `max_bytes`. Archived at this seam as a tool call and its result (path,
  size and mime, not the bytes).
  """
  def external_file_read(agent_id, session_id, path, opts \\ [])
      when is_binary(agent_id) and is_binary(session_id) and is_binary(path) do
    max_bytes = Keyword.fetch!(opts, :max_bytes)
    ctx = external_file_ctx(agent_id, session_id, opts)

    archived(ctx, "fs.read_file", %{"path" => path}, fn ->
      with :ok <- inspector_allows(ctx, "fs.read_file", %{"path" => path}),
           {:ok, stat} <- SalixAgent.FileBackend.stat(ctx, path),
           size = stat_size(stat),
           true <- (is_nil(size) or size <= max_bytes) || {:error, {:too_large, size}},
           {:ok, body, _truncated} <- SalixAgent.FileBackend.read(ctx, path),
           true <- byte_size(body) <= max_bytes || {:error, {:too_large, byte_size(body)}} do
        {:ok, body}
      end
    end)
  end

  @doc """
  An external runtime writes a whole file the agent can see (CMFT
  `cft_vfs_write`), binary content included: `SalixAgent.FileBackend`
  prepares it under storage authorization and the inspector policy, and a
  workspace write commits as one workspace operation. The bytes never enter a
  tool's JSON arguments. Archived at this seam (path and size, not the bytes).
  """
  def external_file_write(agent_id, session_id, path, content, opts \\ [])
      when is_binary(agent_id) and is_binary(session_id) and is_binary(path) and
             is_binary(content) do
    ctx = external_file_ctx(agent_id, session_id, opts)
    args = %{"path" => path, "size" => byte_size(content)}

    archived(ctx, "fs.write_file", args, fn ->
      # Checked on the path before any bytes are stored.
      SalixAgent.Tools.Memory.authorize_events!(
        [%{"type" => "vfs_write", "path" => path}],
        ctx
      )

      with :ok <- inspector_allows(ctx, "fs.write_file", %{"path" => path}),
           {:ok, event} <- SalixAgent.FileBackend.prepare_write(ctx, path, content) do
        commit_external_write(agent_id, path, event)
      end
    end)
  end

  @doc """
  A tool an external runtime (CMFT) runs through a product gateway that
  executes it outside the Session (`task_request.report` on a Swarm Task
  Request's own thread): `fun` runs once, archived at this seam as a tool
  call and its result.
  """
  def external_tool_call(agent_id, session_id, name, args, fun)
      when is_binary(agent_id) and is_binary(session_id) and is_binary(name) and is_map(args) and
             is_function(fun, 0) do
    agent_id
    |> external_file_ctx(session_id, [])
    |> archived(name, args, fun, "cmft-tool:")
  end

  defp commit_external_write(_agent_id, _path, nil), do: {:ok, :written}

  defp commit_external_write(agent_id, path, event) when is_map(event) do
    if SalixAgent.AgentWorkspace.workspace_event?(event) do
      operation_id = "cmft-vfs:" <> SystemsRuntime.Proc.uuid()

      case SalixAgent.AgentActor.commit_workspace_operation(
             agent_id,
             operation_id,
             %{"path" => path},
             [event],
             storage_authorized: true
           ) do
        {:ok, _} ->
          {:ok, :written}

        {:error, _} = error ->
          SalixAgent.AgentWorkspace.discard_prepared_write(event)
          error
      end
    else
      SalixAgent.AgentWorkspace.discard_prepared_write(event)
      {:error, {:bad_request, "#{path} is written with fs.write_file through cft_tool_call"}}
    end
  end

  defp external_file_ctx(agent_id, session_id, opts) do
    {record, policies} =
      case SalixAgent.Control.get_record(agent_id) do
        {:ok, record} ->
          {resolved, _scope} =
            SalixAgent.PolicyDecoder.resolve_agent_policies(%{
              agent_id: agent_id,
              tenant_id: record["tenant_id"],
              group_id: record["group_id"],
              purpose: record["purpose"]
            })

          {record, resolved}

        _ ->
          {unresolved, _scope} = SalixAgent.PolicyDecoder.resolve_agent_policies(nil)
          {%{}, unresolved}
      end

    Map.merge(policies, %{
      agent_id: agent_id,
      session_id: session_id,
      tenant_id: record["tenant_id"],
      group_id: record["group_id"],
      role: record["role"],
      inspector_policy: record["inspector_policy"],
      source_message_ids: Keyword.get(opts, :source_message_ids, []),
      source_message_ids_truncated: Keyword.get(opts, :source_message_ids_truncated, false),
      billing_context: %{"salix_tenant_id" => record["tenant_id"]}
    })
  end

  defp inspector_allows(ctx, name, args) do
    if SalixAgent.InspectorPolicy.allowed_tool?(ctx, name, args),
      do: :ok,
      else: {:error, {:bad_request, SalixAgent.InspectorPolicy.refusal()}}
  end

  defp stat_size(%{size: size}) when is_integer(size), do: size
  defp stat_size(%{"size" => size}) when is_integer(size), do: size
  defp stat_size(_stat), do: nil

  defp archived(ctx, name, args, fun, id_prefix \\ "cmft-vfs:") do
    call = %{"id" => id_prefix <> SystemsRuntime.Proc.uuid(), "name" => name, "args" => args}
    _ = SalixAgent.EventArchive.Emit.tool_calls(ctx, [call])

    result =
      try do
        fun.()
      rescue
        error -> {:error, {:bad_request, Exception.message(error)}}
      end

    summary =
      case result do
        {:ok, body} when is_binary(body) -> %{"status" => "ok", "size" => byte_size(body)}
        {:ok, _} -> %{"status" => "ok"}
        {:error, reason} -> %{"status" => "error", "error" => inspect(reason)}
      end

    _ =
      SalixAgent.EventArchive.Emit.tool_results(ctx, [
        Map.merge(%{"id" => call["id"], "name" => name, "args" => args}, summary)
      ])

    result
  end

  @doc """
  An external runtime's live state for one Session (CMFT station draft):
  `"working"` shows the agent composing, `"idle"` clears it. Runs on the agent
  owner, where the Session's activity surface lives.

  Options:

    * `:source`, `{source_message_id, trusted_origin}` of the input the
      runtime answers (its thread's latest input), which places the draft
      text;
    * `:step`, the tool the runtime runs now on its own machine (`name`,
      `id`), named as a Comma tool (`SalixAgent.ActivityEvent.external_tool_name/1`).
  """
  def external_activity(agent_id, session_id, status, preview, opts \\ [])
      when is_binary(agent_id) and is_binary(session_id) do
    step = Keyword.get(opts, :step)

    case status do
      "idle" ->
        SalixAgent.ExternalTurnSources.clear(agent_id, session_id)
        SalixAgent.ActivityEvent.idle(agent_id, session_id)
        clear_external_draft(agent_id, session_id)

        case Keyword.get(opts, :source_message_ids, []) do
          [_ | _] = ids -> SalixAgent.ExternalTurnSources.seen(agent_id, session_id, ids)
          _ -> :ok
        end

        unsettled = SalixAgent.ExternalTurnSources.turn_ended(agent_id, session_id)
        {:ok, %{"status" => "idle", "unsettled" => unsettled}}

      "working" when is_map(step) ->
        SalixAgent.ExternalTurnSources.touch(agent_id, session_id)
        SalixAgent.ActivityEvent.external(agent_id, session_id, {:tool, step})
        {:ok, %{"status" => status}}

      "working" when is_binary(preview) and preview != "" ->
        SalixAgent.ExternalTurnSources.touch(agent_id, session_id)
        SalixAgent.ActivityEvent.external(agent_id, session_id, :typing)
        put_external_draft(agent_id, session_id, preview, Keyword.get(opts, :source))
        {:ok, %{"status" => status}}

      "working" ->
        SalixAgent.ExternalTurnSources.touch(agent_id, session_id)
        SalixAgent.ActivityEvent.external(agent_id, session_id, :thinking)
        {:ok, %{"status" => status}}

      _ ->
        {:ok, %{"status" => status}}
    end
  end

  @doc """
  A tool an external runtime calls through Comma (`SalixAgent.ExternalToolCall`)
  becomes the step of its running turn. A call outside a turn (no external
  activity on the Session) shows nothing. Runs on the agent owner.
  """
  def external_tool_step(agent_id, session_id, call)
      when is_binary(agent_id) and is_binary(session_id) and is_map(call) do
    case SalixAgent.ActivitySurface.get_session(agent_id, session_id) do
      %{"runtime_kind" => "external"} ->
        SalixAgent.ActivityEvent.external(agent_id, session_id, {:tool, call})

      _none ->
        :ok
    end
  end

  # The draft is shown where a cloud draft of the input would show: the
  # visible-reply scope the kernel derives for that one input from its
  # trusted origin (`SalixAgent.VisibleReplyScope.derive/2`), without the
  # Session (an external runtime's Session holds no turn). An input with no
  # such scope (not a person's Comma chat message) shows no draft text; the
  # activity line still says the agent is composing.
  defp put_external_draft(agent_id, session_id, preview, {source_id, %{} = origin})
       when is_binary(source_id) and source_id != "" do
    session =
      SalixAgent.InternalSession.open(%{
        messages: [
          %{
            id: 1,
            role: "user",
            no_wake: true,
            source_message_id: source_id,
            trusted_origin: origin
          }
        ],
        events: [],
        visible_reply_egress_facts: %{},
        last_ack_message_id: 0,
        visible_reply_repair: nil
      })

    try do
      with {:ok, scope} <- SalixAgent.VisibleReplyScope.derive(session, [source_id]) do
        # The cloud loop gives an activation a random response identity when
        # it installs it; an external turn installs none, so its draft is
        # keyed by one derived from the turn's exact input (same `rsp_` form).
        SalixAgent.DraftSurface.put(
          agent_id,
          session_id,
          Map.put(
            scope,
            "response_identity",
            external_response_identity(agent_id, session_id, [source_id])
          ),
          preview
        )
      end
    after
      SalixAgent.InternalSession.release(session)
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp put_external_draft(_agent_id, _session_id, _preview, _source), do: :ok

  defp external_response_identity(agent_id, session_id, source_ids) do
    digest =
      :crypto.hash(:sha256, :erlang.term_to_binary({agent_id, session_id, source_ids}))
      |> Base.url_encode64(padding: false)
      |> binary_part(0, 24)

    "rsp_" <> digest
  end

  defp clear_external_draft(agent_id, session_id) do
    case SalixAgent.DraftSurface.get(agent_id, session_id) do
      %{"response_key" => key} ->
        SalixAgent.DraftSurface.clear(agent_id, session_id, %{"response_identity" => key})

      _ ->
        :ok
    end

    :ok
  rescue
    _ -> :ok
  end

  def complete_async_tool_call(agent_id, session_id, tool_call_id, result, meta, opts \\ [])
      when is_binary(agent_id) and is_binary(session_id) and is_binary(tool_call_id) and
             is_map(result) and is_map(meta) do
    with :ok <- Control.ensure_not_stopped(agent_id) do
      InternalSessionFleet.complete_async_tool_call(
        agent_id,
        session_id,
        tool_call_id,
        result,
        meta,
        opts
      )
    end
  end

  def update_async_tool_call_progress(agent_id, session_id, tool_call_id, progress, opts \\ [])
      when is_binary(agent_id) and is_binary(session_id) and is_binary(tool_call_id) and
             is_map(progress) do
    with :ok <- Control.ensure_not_stopped(agent_id) do
      InternalSessionFleet.update_async_tool_call_progress(
        agent_id,
        session_id,
        tool_call_id,
        progress,
        opts
      )
    end
  end

  def consult_worker_session(agent_id, session_id, question, request_id, _opts \\ [])
      when is_binary(agent_id) and is_binary(session_id) and is_binary(question) and
             is_binary(request_id) do
    with :ok <- Control.ensure_not_stopped(agent_id),
         {:ok, runtime_kind} <- SessionDelivery.session_birth_runtime(agent_id, session_id) do
      case runtime_kind do
        :internal ->
          agent_id
          |> MemoryConsultationRuntime.consult_internal(session_id, question)
          |> consultation_runtime_result("internal")

        # A retired Session has no runtime to consult.
        _retired_or_new ->
          {:error, :not_found}
      end
    end
  end

  defp consultation_runtime_result({:ok, result}, runtime_kind) when is_map(result),
    do: {:ok, Map.put(result, "runtime_kind", runtime_kind)}

  defp consultation_runtime_result({:error, _reason} = error, _runtime_kind), do: error
end
