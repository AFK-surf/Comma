defmodule SalixVerifiedKernel.Session.RevisionFence do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{
    BatchExecution,
    Effect,
    Lifecycle,
    PendingRevision,
    Revision,
    StorageAddress,
    StorageCommit
  }

  def invalid, do: {nil, {:raised, {:invalid_observation, []}}}

  def prepared(cursor, key, state),
    do: {:session_fence_prepared, PendingRevision.pack(cursor), key, state}

  def prepare(cursor, key, observations) do
    if not StorageAddress.agrees?(cursor.working, key) do
      {nil, {:error, :session_key_mismatch}}
    else
      case Effect.run_raw(observations, fn -> Lifecycle.prepare_write(cursor.working) end) do
        {:ok, {:ok, state}, rest} ->
          if Effect.settled?(rest),
            do: {prepared(cursor, key, state), {:prepared}},
            else: invalid()

        {:ok, {:error, reason}, _rest} ->
          {nil, {:error, reason}}

        {:observe, request, _remaining} ->
          {{:session_fence_preparing, PendingRevision.pack(cursor), key, observations},
           {:observe, request}}

        {:raised, reason} ->
          {nil, {:raised, reason}}

        _ ->
          invalid()
      end
    end
  end

  def metadata_events(token, reasons, activity, revision, flush, epoch, node) do
    base = [
      %{
        "type" => "session_stamp",
        "work_index_token" => token,
        "work_index_reasons" => reasons
      },
      %{"type" => "session_stamp", "activity_revision" => activity},
      %{"type" => "session_stamp", "storage_revision" => revision, "flush_id" => flush}
    ]

    if is_integer(epoch) do
      base ++
        [%{"type" => "session_stamp", "runtime_epoch" => epoch, "runtime_node" => node}]
    else
      base
    end
  end

  def accept_metadata(cursor, key, {state, {:done}}) when not is_nil(state),
    do: {{:session_fence_stamped, PendingRevision.pack(cursor), key, state}, {:stamped}}

  def accept_metadata(cursor, key, {batch, response}) when not is_nil(batch),
    do: {{:session_fence_batch, PendingRevision.pack(cursor), key, batch}, response}

  def accept_metadata(_cursor, _key, {nil, response}), do: {nil, response}

  def encode(cursor, key, state) do
    case StorageCommit.resident(state, :start, {key, cursor.revision}) do
      {commit, request} when not is_nil(commit) ->
        {{:session_fence_cas, commit}, request}

      {nil, response} ->
        {nil, response}
    end
  end

  def resident(current, operation, args) do
    case {operation, current, args} do
      {:start, saved, {key, observations}} when not is_nil(saved) and is_list(observations) ->
        case Revision.unpack(saved) do
          nil -> invalid()
          cursor -> prepare(Revision.candidate(cursor), key, observations)
        end

      {:resume, {:session_fence_preparing, saved, key, observations}, observation}
      when is_list(observations) ->
        case PendingRevision.unpack(saved) do
          nil -> invalid()
          cursor -> prepare(cursor, key, observations ++ [observation])
        end

      {:view, {:session_fence_prepared, _, _, state}, _} ->
        {state, {:done}}

      {:stamp, {:session_fence_prepared, saved, key, state},
       {token, reasons, activity, revision, flush, epoch, node}} ->
        case PendingRevision.unpack(saved) do
          nil ->
            invalid()

          cursor ->
            events = metadata_events(token, reasons, activity, revision, flush, epoch, node)
            accept_metadata(cursor, key, BatchExecution.next(state, events))
        end

      {op, {:session_fence_batch, saved, key, batch}, _} when op in [:run, :resume] ->
        case PendingRevision.unpack(saved) do
          nil ->
            invalid()

          cursor ->
            accept_metadata(cursor, key, BatchExecution.resident(batch, op, args))
        end

      {:encode, {:session_fence_stamped, saved, key, state}, _} ->
        case PendingRevision.unpack(saved) do
          nil -> invalid()
          cursor -> encode(cursor, key, state)
        end

      {:cas_result, {:session_fence_cas, commit}, result} ->
        StorageCommit.resident(commit, :resume, result)

      {:cas_revision, {:session_fence_cas, commit}, result} ->
        Revision.committed_result(StorageCommit.resident(commit, :resume, result))

      _ ->
        invalid()
    end
  end
end
