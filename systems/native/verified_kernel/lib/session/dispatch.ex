defmodule SalixVerifiedKernel.Session.Dispatch do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{
    ArchivePublication,
    BatchExecution,
    CommandDriver,
    Data,
    Kernel,
    Lifecycle,
    Ops,
    PendingRevision,
    Query,
    Revision,
    RevisionFence,
    Schema,
    StorageAddress,
    StorageCommit
  }

  defp missing, do: {nil, {:error, :session, "missing_state"}}

  defp decode_snapshot(bytes) when is_binary(bytes) do
    SalixVerifiedKernel.ensure_atoms_loaded()

    try do
      case :erlang.binary_to_term(bytes, [:safe, :used]) do
        {term, used} when used == byte_size(bytes) -> {:ok, term}
        _ -> :error
      end
    rescue
      ArgumentError -> :error
    end
  end

  defp unwrap_snapshot({:comma_internal_session, 3, state}) when is_map(state), do: {:ok, state}

  defp unwrap_snapshot(state) when is_map(state) do
    if Map.has_key?(state, :__struct__), do: {:ok, state}, else: :error
  end

  defp unwrap_snapshot(_), do: :error

  defp finish_lifecycle({:done, {:ok, next}}), do: {next, {:ok, {:done}}}
  defp finish_lifecycle({:done, {:error, reason}}), do: {nil, {:ok, {:failed, reason}}}
  defp finish_lifecycle({:done, next}), do: {next, {:ok, {:done}}}

  defp finish_lifecycle(other) do
    {resident, response} = Kernel.detach(other)
    {resident, {:ok, response}}
  end

  defp run_lifecycle(name, args, state, observations) do
    case Ops.lookup_op(Query.lifecycle_table(), name) do
      {:ok, op} -> finish_lifecycle(Ops.run_op(:lifecycle, name, args, op, state, observations))
      :error -> {nil, {:error, :session, "unknown_operation"}}
    end
  end

  defp run_query(name, args, state, observations) do
    case Ops.lookup_op(Query.query_table(), name) do
      {:ok, op} ->
        {_resident, response} =
          Kernel.detach(Ops.run_op(:query, name, args, op, state, observations))

        {state, {:ok, response}}

      :error ->
        {nil, {:error, :session, "unknown_query"}}
    end
  end

  defp resume_op(state, {:op, kind, name, args, observations}, observation)
       when is_list(observations) do
    if not Schema.admissible?(observation) do
      {nil,
       {:ok, {:raised, {:schema, ["continuations and observations must contain Session data"]}}}}
    else
      if kind === :lifecycle do
        run_lifecycle(name, args, state, observations ++ [observation])
      else
        run_query(name, args, state, observations ++ [observation])
      end
    end
  end

  defp resume_op(state, token, observation) do
    {next, response} =
      Kernel.detach(Kernel.resume_trusted(Kernel.attach(state, token), observation))

    {next, {:ok, response}}
  end

  defp load_snapshot(bytes, prelude) do
    with {:ok, snapshot} <- decode_snapshot(bytes),
         {:ok, state} <- unwrap_snapshot(snapshot) do
      case run_lifecycle(:normalize, nil, state, prelude) do
        {next, response} when not is_nil(next) ->
          if Schema.admissible?(next, true) do
            {next, response}
          else
            {nil, {:ok, {:failed, :invalid_snapshot}}}
          end

        other ->
          other
      end
    else
      _ -> {nil, {:ok, {:failed, :invalid_snapshot}}}
    end
  end

  defp read_failed(reason), do: {nil, {:ok, {:error, reason}}}

  defp read_finish(agent, session, object_key, etag, state) do
    cond do
      Map.get(state, :agent_id) !== agent ->
        read_failed(:session_agent_id_mismatch)

      not Data.valid_id?(Map.get(state, :session_id), "ses1") ->
        read_failed(:invalid_session_id)

      Map.get(state, :session_id) !== session ->
        read_failed(:session_id_mismatch)

      object_key !== StorageAddress.key(agent, session) ->
        read_failed(:session_key_mismatch)

      true ->
        operation = if is_nil(etag), do: :fresh, else: :init
        {cursor, _} = Revision.resident(state, operation, etag)
        {cursor, {:ok, {:loaded}}}
    end
  end

  defp read_accept(agent, session, object_key, etag, {state, {:ok, {:done}}})
       when not is_nil(state) do
    read_finish(agent, session, object_key, etag, state)
  end

  defp read_accept(agent, session, object_key, etag, {state, {:ok, {:observe, request, token}}})
       when not is_nil(state) do
    {{:session_read_loading, agent, session, object_key, etag, state, token},
     {:ok, {:observe, request}}}
  end

  defp read_accept(_agent, _session, _object_key, _etag, _other),
    do: read_failed(:invalid_session_snapshot)

  defp read_revision(_current, :start, {agent, session})
       when is_binary(agent) and is_binary(session) do
    if Data.valid_id?(session, "ses1") do
      key = StorageAddress.key(agent, session)
      {{:session_read_pending, agent, session, key}, {:ok, {:read, key}}}
    else
      read_failed(:invalid_session_id)
    end
  end

  defp read_revision(
         {:session_read_pending, agent, session, object_key},
         :read_result,
         {{:ok, bytes, etag}, observations}
       )
       when is_binary(bytes) and is_list(observations) do
    if Schema.admissible?(observations) do
      read_accept(agent, session, object_key, etag, load_snapshot(bytes, observations))
    else
      read_failed(:invalid_session_snapshot)
    end
  end

  defp read_revision(
         {:session_read_pending, _agent, _session, _object_key},
         :read_result,
         {{:error, reason}, _}
       ) do
    read_failed(reason)
  end

  defp read_revision(
         {:session_read_loading, agent, session, object_key, etag, state, token},
         :resume,
         observation
       ) do
    read_accept(agent, session, object_key, etag, resume_op(state, token, observation))
  end

  defp read_revision(_current, _operation, _args), do: read_failed(:invalid_observation)

  def call(resident, :session_read, operation, payload),
    do: read_revision(resident, operation, payload)

  def call(resident, :session_command_driver, operation, payload) do
    {next, response} = CommandDriver.resident(resident, operation, payload)
    {next, {:ok, response}}
  end

  def call(resident, :session_revision, operation, payload) do
    {next, response} = Revision.resident(resident, operation, payload)
    {next, {:ok, response}}
  end

  def call(resident, :session_fence, operation, payload) do
    {next, response} = RevisionFence.resident(resident, operation, payload)
    {next, {:ok, response}}
  end

  def call(resident, :session_pending, operation, payload) do
    {next, response} = PendingRevision.resident(resident, operation, payload)
    {next, {:ok, response}}
  end

  def call(resident, :session_batch, operation, payload) do
    {next, response} = BatchExecution.resident(resident, operation, payload)
    {next, {:ok, response}}
  end

  def call(resident, :session_commit, operation, payload) do
    {next, response} = StorageCommit.resident(resident, operation, payload)
    {next, {:ok, response}}
  end

  def call(resident, :session_archive, operation, payload) do
    {next, response} = ArchivePublication.resident(resident, operation, payload)
    {next, {:ok, response}}
  end

  def call(_resident, :session, :open, state) do
    if is_map(state) and Schema.admissible?(state, true) do
      {state, {:ok, :opened}}
    else
      {nil, {:error, :session, "invalid_state"}}
    end
  end

  def call(_resident, :session, :new, {args, prelude}) when is_list(prelude) do
    if Schema.admissible?(prelude) do
      run_lifecycle(:new, args, nil, prelude)
    else
      {nil, {:error, :session, "invalid_prelude"}}
    end
  end

  def call(_resident, :session, :new, args), do: run_lifecycle(:new, args, nil, [])

  def call(_resident, :session, :load, bytes) when is_binary(bytes),
    do: load_snapshot(bytes, [])

  def call(_resident, :session, :load, {bytes, prelude})
      when is_binary(bytes) and is_list(prelude) do
    if Schema.admissible?(prelude) do
      load_snapshot(bytes, prelude)
    else
      {nil, {:error, :session, "invalid_prelude"}}
    end
  end

  def call(_resident, :session, :admit, bytes) when is_binary(bytes) do
    with {:ok, snapshot} <- decode_snapshot(bytes),
         {:ok, state} <- unwrap_snapshot(snapshot),
         true <- Schema.admissible?(state, true) do
      {state, {:ok, {:done}}}
    else
      _ -> {nil, {:ok, {:failed, :invalid_snapshot}}}
    end
  end

  def call(nil, :session, :persist, _payload), do: missing()

  def call(state, :session, :persist, _payload) do
    persistable = Lifecycle.persistable(state)
    bytes = :erlang.term_to_binary({:comma_internal_session, 3, persistable}, minor_version: 2)
    {state, {:ok, bytes}}
  catch
    {:raised, _reason} -> {nil, {:error, :session, "persist_failed"}}
  end

  def call(nil, :session, :lifecycle, _payload), do: missing()

  def call(state, :session, :lifecycle, {name, args, prelude}) when is_list(prelude) do
    if Schema.admissible?(prelude) do
      run_lifecycle(name, args, state, prelude)
    else
      {nil, {:error, :session, "invalid_prelude"}}
    end
  end

  def call(state, :session, :lifecycle, {name, args}),
    do: run_lifecycle(name, args, state, [])

  def call(nil, :session, :query, _payload), do: missing()

  def call(state, :session, :query, {name, args, prelude}) when is_list(prelude) do
    if Schema.admissible?(prelude) do
      run_query(name, args, state, prelude)
    else
      {nil, {:error, :session, "invalid_prelude"}}
    end
  end

  def call(state, :session, :query, {name, args}), do: run_query(name, args, state, [])

  def call(nil, :session, :get, _field), do: missing()
  def call(state, :session, :get, field), do: {state, {:ok, {:value, Map.get(state, field)}}}

  def call(nil, :session, :step, _payload), do: missing()

  def call(state, :session, :step, {event, prelude}) when is_list(prelude) do
    {next, response} = Kernel.detach(Kernel.run_trusted(state, event, prelude))
    {next, {:ok, response}}
  end

  def call(state, :session, :step, event) do
    {next, response} = Kernel.detach(Kernel.run_trusted(state, event, []))
    {next, {:ok, response}}
  end

  def call(nil, :session, :resume, _payload), do: missing()

  def call(state, :session, :resume, {token, observation}),
    do: resume_op(state, token, observation)

  def call(nil, :session, :export, _payload), do: missing()
  def call(state, :session, :export, _payload), do: {state, {:ok, state}}

  def call(_resident, _domain, _operation, _payload),
    do: {nil, {:error, :wire, "unsupported_request"}}
end
