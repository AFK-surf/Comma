defmodule SalixVerifiedKernel.Session.CommandDriver do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{
    Command,
    Effect,
    PendingRevision,
    Revision,
    RevisionFence
  }

  def invalid, do: Revision.invalid()

  def rejected(context, continuation, reason, candidate) do
    base = Revision.baseline(context)

    {{:session_command_driver_rejected, Revision.pack(base), continuation, reason, candidate},
     {:rejected, reason}}
  end

  def prepared_write(context, continuation, events, hwm) do
    {{:session_command_driver_write, Revision.pack(context), continuation, events, hwm},
     {:validate_write, events}}
  end

  @timestamp_types [
    "session_created",
    "status",
    "activity_status",
    "wait_set",
    "wait_clear"
  ]

  def needs_timestamp?(event) do
    Map.get(event, "type") in @timestamp_types and not is_integer(Map.get(event, "created_at"))
  end

  def issue_write(context, continuation, events, hwm) do
    if Enum.any?(events, &(is_map(&1) and needs_timestamp?(&1))) do
      {{:session_command_driver_write_time, Revision.pack(context), continuation, events, hwm},
       {:observe, :time}}
    else
      prepared_write(context, continuation, events, hwm)
    end
  end

  def effect_result_valid?(request, result) do
    case {request, result} do
      {{:random, _}, bin} when is_binary(bin) -> true
      {{:authorize, _}, :none} -> true
      {{:authorize, _}, :ok} -> true
      {{:authorize, _}, {:error, _}} -> true
      {{:workspace, _, _, _, _}, :ok} -> true
      {{:workspace, _, _, _, _}, {:error, _}} -> true
      {{:notify, _, _}, :ok} -> true
      {{:notify, _, _}, {:error, _}} -> true
      {{:draft_clear, _}, :ok} -> true
      {{:draft_clear, _}, {:error, _}} -> true
      _ -> false
    end
  end

  def issue(context, {:return, result, checkpoint}),
    do: {Revision.pack(context), {:return, result, checkpoint}}

  def issue(context, {:perform, {:write, events, []}, continuation}) when is_list(events),
    do: issue_write(context, continuation, events, nil)

  def issue(context, {:perform, {:write, events, [{:hwm, hwm}]}, continuation})
      when is_list(events),
      do: issue_write(context, continuation, events, hwm)

  def issue(
        context,
        {:perform, {:write, events, [{:hwm, hwm}, {:on_conflict, :error}]}, continuation}
      )
      when is_list(events),
      do: issue_write(context, continuation, events, hwm)

  def issue(context, {:perform, :durable_fence, continuation}),
    do: {{:session_command_driver_fence, Revision.pack(context), continuation}, {:fence}}

  def issue(context, {:perform, request, continuation}) do
    case request do
      {:workspace, _, _, _, _} ->
        {{:session_command_driver_effect, Revision.pack(context), continuation, request},
         {:effect, request}}

      {:notify, _, _} ->
        {{:session_command_driver_effect, Revision.pack(context), continuation, request},
         {:effect, request}}

      {:authorize, _} ->
        {{:session_command_driver_effect, Revision.pack(context), continuation, request},
         {:effect, request}}

      {:random, _} ->
        {{:session_command_driver_effect, Revision.pack(context), continuation, request},
         {:effect, request}}

      {:draft_clear, _} ->
        {{:session_command_driver_effect, Revision.pack(context), continuation, request},
         {:effect, request}}

      {:input_dedupe, _} ->
        {{:session_command_driver_effect, Revision.pack(context), continuation, request},
         {:effect, request}}

      _ ->
        invalid()
    end
  end

  def issue(_context, _other), do: invalid()

  def query(context, operation, args, observations) do
    working = Revision.candidate(context).working

    call =
      case operation do
        :start -> Effect.run_raw(observations, fn -> Command.start(working, args) end)
        :resume -> Effect.run_raw(observations, fn -> Command.resume(working, args) end)
        _ -> {:raised, {:invalid_observation, []}}
      end

    case call do
      {:ok, result, rest} ->
        if Effect.settled?(rest), do: issue(context, result), else: invalid()

      {:observe, request, _remaining} ->
        {{:session_command_driver_query, Revision.pack(context), operation, args, observations},
         {:observe, request}}

      {:raised, reason} ->
        {nil, {:raised, reason}}
    end
  end

  def accept_write(_context, continuation, {saved, {:done}}) when not is_nil(saved) do
    case PendingRevision.unpack(saved) do
      nil -> invalid()
      pending -> query({:pending, pending}, :resume, {continuation, :ok}, [])
    end
  end

  def accept_write(context, continuation, {batch, response}) when not is_nil(batch),
    do: {{:session_command_driver_batch, Revision.pack(context), continuation, batch}, response}

  def accept_write(_context, _continuation, {nil, response}), do: {nil, response}

  def accept_fence(context, continuation, {nil, {:error, reason}}),
    do: rejected(context, continuation, reason, Revision.candidate(context).working)

  def accept_fence(context, continuation, {fence, response}) when not is_nil(fence),
    do: {{:session_command_driver_fencing, Revision.pack(context), continuation, fence}, response}

  def accept_fence(_context, _continuation, {nil, response}), do: {nil, response}

  def accept_cas(_context, continuation, {saved, {:committed}}) when not is_nil(saved) do
    case Revision.unpack(saved) do
      {:committed, state, etag} ->
        {{:session_command_driver_confirmed, Revision.pack({:committed, state, etag}),
          continuation}, {:committed}}

      _ ->
        invalid()
    end
  end

  def accept_cas(context, continuation, {candidate, {:error, reason}}) when not is_nil(candidate),
    do: rejected(context, continuation, reason, candidate)

  def accept_cas(_context, _continuation, {nil, response}), do: {nil, response}
  def accept_cas(_context, _continuation, _other), do: invalid()

  def accept_pg(continuation, {saved, {:done}}) when not is_nil(saved),
    do: {{:session_command_driver_pg, saved, continuation}, {:prepared}}

  def accept_pg(continuation, {batch, response}) when not is_nil(batch),
    do: {{:session_command_driver_pg_batch, continuation, batch}, response}

  def accept_pg(_continuation, {nil, response}), do: {nil, response}

  def prepare_pg(context, continuation, storage_revision, epoch, node, activity) do
    stamp = %{
      "type" => "session_stamp",
      "storage_revision" => storage_revision,
      "runtime_epoch" => epoch,
      "runtime_node" => node,
      "activity_revision" => activity
    }

    accept_pg(continuation, Revision.resident(Revision.pack(context), :write, {[stamp], nil}))
  end

  def committed_pg(context, continuation, revision) do
    case Revision.resident(Revision.pack(context), :commit_delta, revision) do
      {saved, {:done}} when not is_nil(saved) ->
        {{:session_command_driver_confirmed, saved, continuation}, {:committed}}

      other ->
        other
    end
  end

  def context_of(current) do
    case Revision.unpack(current) do
      nil ->
        case current do
          {:session_command_driver_write, saved, _, _, _} -> Revision.unpack(saved)
          {:session_command_driver_write_time, saved, _, _, _} -> Revision.unpack(saved)
          {:session_command_driver_fence, saved, _} -> Revision.unpack(saved)
          {:session_command_driver_effect, saved, _, _} -> Revision.unpack(saved)
          {:session_command_driver_batch, saved, _, _} -> Revision.unpack(saved)
          {:session_command_driver_fencing, saved, _, _} -> Revision.unpack(saved)
          {:session_command_driver_confirmed, saved, _} -> Revision.unpack(saved)
          {:session_command_driver_rejected, saved, _, _, _} -> Revision.unpack(saved)
          {:session_command_driver_query, saved, _, _, _} -> Revision.unpack(saved)
          {:session_command_driver_pg, saved, _} -> Revision.unpack(saved)
          _ -> nil
        end

      context ->
        context
    end
  end

  def resident(current, operation, args) do
    case {operation, current, args} do
      {:start, saved, {input_args, observations}}
      when not is_nil(saved) and is_list(observations) ->
        with_context(saved, fn context -> query(context, :start, input_args, observations) end)

      {:view, value, _} when not is_nil(value) ->
        case context_of(value) do
          nil ->
            invalid()

          context ->
            c = Revision.candidate(context)
            {c.working, {:view, c.revision, Revision.pending?(context)}}
        end

      {:revision, value, _} when not is_nil(value) ->
        case context_of(value) do
          nil -> invalid()
          context -> {Revision.pack(context), {:done}}
        end

      {:resume, {:session_command_driver_query, saved, mode, query_args, observations},
       observation}
      when is_list(observations) ->
        with_context(saved, fn context ->
          query(context, mode, query_args, observations ++ [observation])
        end)

      {:resume, {:session_command_driver_write_time, saved, continuation, events, hwm},
       {:ok, milliseconds}}
      when is_list(events) and is_integer(milliseconds) ->
        with_context(saved, fn context ->
          now_sec = div(milliseconds, 1000)
          stamped = Enum.map(events, &Command.timestamp_lifecycle(&1, now_sec))
          prepared_write(context, continuation, stamped, hwm)
        end)

      {:write_result, {:session_command_driver_write, saved, continuation, events, hwm}, result}
      when is_list(events) ->
        with_context(saved, fn context ->
          case result do
            :ok ->
              accept_write(
                context,
                continuation,
                Revision.resident(Revision.pack(context), :write, {events, hwm})
              )

            {:error, _} ->
              query(context, :resume, {continuation, result}, [])

            _ ->
              invalid()
          end
        end)

      {:write_hits, {:session_command_driver_write, saved, continuation, events, hwm}, hits}
      when is_list(hits) ->
        with_context(saved, fn context ->
          case Effect.run([], fn -> Revision.with_input_hits(context, hits) end) do
            {:ok, next} ->
              {{:session_command_driver_write, Revision.pack(next), continuation, events, hwm},
               {:validate_write, events}}

            {:raised, reason} ->
              {nil, {:raised, reason}}

            _ ->
              invalid()
          end
        end)

      {:effect_result, {:session_command_driver_effect, saved, continuation, request}, result} ->
        with_context(saved, fn context ->
          if effect_result_valid?(request, result) do
            query(context, :resume, {continuation, result}, [])
          else
            invalid()
          end
        end)

      {:identity_result,
       {:session_command_driver_effect, saved, continuation, {:input_dedupe, _}}, hits}
      when is_list(hits) ->
        with_context(saved, fn context ->
          case Effect.run([], fn -> Revision.with_input_hits(context, hits) end) do
            {:ok, next} -> query(next, :resume, {continuation, hits}, [])
            {:raised, reason} -> {nil, {:raised, reason}}
            _ -> invalid()
          end
        end)

      {op, {:session_command_driver_batch, saved, continuation, batch}, _}
      when op in [:run, :resume] ->
        with_context(saved, fn context ->
          accept_write(context, continuation, PendingRevision.resident(batch, op, args))
        end)

      {:fence_start, {:session_command_driver_fence, saved, continuation}, {key, observations}}
      when is_list(observations) ->
        with_context(saved, fn context ->
          accept_fence(
            context,
            continuation,
            RevisionFence.resident(
              PendingRevision.pack(Revision.candidate(context)),
              :start,
              {key, observations}
            )
          )
        end)

      {:pg_prepare, {:session_command_driver_fence, saved, continuation},
       {storage_revision, epoch, node, activity}} ->
        with_context(saved, fn context ->
          prepare_pg(context, continuation, storage_revision, epoch, node, activity)
        end)

      {op, {:session_command_driver_pg_batch, continuation, batch}, _}
      when op in [:run, :resume] ->
        accept_pg(continuation, PendingRevision.resident(batch, op, args))

      {:pg_committed, {:session_command_driver_pg, saved, continuation}, revision} ->
        with_context(saved, fn context -> committed_pg(context, continuation, revision) end)

      {:pg_committed, {:session_command_driver_fence, saved, continuation}, revision} ->
        with_context(saved, fn context -> committed_pg(context, continuation, revision) end)

      {:fence_clean, {:session_command_driver_fence, saved, continuation}, _} ->
        with_context(saved, fn context ->
          if Revision.pending?(context) do
            invalid()
          else
            {{:session_command_driver_confirmed, Revision.pack(context), continuation},
             {:committed}}
          end
        end)

      {:fence_reject, {:session_command_driver_fence, saved, continuation}, {:error, reason}} ->
        with_context(saved, fn context ->
          rejected(context, continuation, reason, Revision.candidate(context).working)
        end)

      {:fence_view, {:session_command_driver_fencing, _, _, fence}, _} ->
        RevisionFence.resident(fence, :view, nil)

      {:cas_result, {:session_command_driver_fencing, saved, continuation, fence}, result} ->
        with_context(saved, fn context ->
          accept_cas(
            context,
            continuation,
            RevisionFence.resident(fence, :cas_revision, result)
          )
        end)

      {op, {:session_command_driver_fencing, saved, continuation, fence}, _}
      when op in [:resume, :run, :stamp, :encode] ->
        with_context(saved, fn context ->
          accept_fence(context, continuation, RevisionFence.resident(fence, op, args))
        end)

      {:next, {:session_command_driver_confirmed, saved, continuation}, _} ->
        with_context(saved, fn context -> query(context, :resume, {continuation, :ok}, []) end)

      {:next, {:session_command_driver_rejected, saved, continuation, reason, _}, _} ->
        with_context(saved, fn context ->
          query(context, :resume, {continuation, {:error, reason}}, [])
        end)

      {:candidate, {:session_command_driver_rejected, _, _, _, candidate}, _} ->
        {candidate, {:done}}

      _ ->
        invalid()
    end
  end

  defp with_context(saved, fun) do
    case Revision.unpack(saved) do
      nil -> invalid()
      context -> fun.(context)
    end
  end
end
