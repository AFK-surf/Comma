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

  @doc "`execute_session_tool/5` with the acting person bound apart (`AgentActor`)."
  def execute_bound_session_tool(agent_id, session_id, tool_name, attrs, opts)
      when is_binary(agent_id) and is_binary(session_id) and is_binary(tool_name) and
             is_map(attrs) and is_list(opts) do
    with :ok <- Control.ensure_not_stopped(agent_id) do
      InternalSessionFleet.execute_bound_tool(agent_id, session_id, tool_name, attrs, opts)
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
    record =
      case SalixAgent.Control.get_record(agent_id) do
        {:ok, record} -> record
        _ -> %{}
      end

    %{
      agent_id: agent_id,
      session_id: session_id,
      tenant_id: record["tenant_id"],
      group_id: record["group_id"],
      role: record["role"],
      inspector_policy: record["inspector_policy"],
      source_message_ids: Keyword.get(opts, :source_message_ids, []),
      billing_context: %{"salix_tenant_id" => record["tenant_id"]}
    }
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
  """
  def external_activity(agent_id, session_id, status, preview)
      when is_binary(agent_id) and is_binary(session_id) do
    case status do
      "idle" ->
        SalixAgent.ActivityEvent.idle(agent_id, session_id)
        clear_external_draft(agent_id, session_id)

      "working" when is_binary(preview) and preview != "" ->
        SalixAgent.ActivityEvent.external(agent_id, session_id, :typing)
        put_external_draft(agent_id, session_id, preview)

      "working" ->
        SalixAgent.ActivityEvent.external(agent_id, session_id, :thinking)

      _ ->
        :ok
    end

    {:ok, %{"status" => status}}
  end

  # The draft is shown where the Session's current user activation would show
  # a cloud draft: its visible-reply scope, which the Session's owner reads
  # from the revision it holds. A Session with no such activation shows no
  # draft text (the activity line still says it is composing).
  defp put_external_draft(agent_id, session_id, preview) do
    with {:ok, ids, scope} <-
           SalixAgent.InternalSessionFleet.external_reply_scope(agent_id, session_id,
             timeout: 5_000
           ) do
      # The cloud loop gives an activation a random response identity when it
      # installs it; an external turn installs none, so its draft is keyed by
      # one derived from the turn's exact inputs (same `rsp_` form).
      SalixAgent.DraftSurface.put(
        agent_id,
        session_id,
        Map.put(
          scope,
          "response_identity",
          external_response_identity(agent_id, session_id, ids)
        ),
        preview
      )
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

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
