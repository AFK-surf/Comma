defmodule SalixAgent.ConversationConsumer do
  @moduledoc false

  alias SalixAgent.{
    AgentActor,
    InternalSession,
    InternalSessionStore
  }

  alias SalixAgent.AgentActor.SessionDelivery

  def adapter, do: SystemsRuntime.get_env(:salix_agent, :conversation_source_mod)

  def consume(agent_id, source, owner, cached_progress \\ nil) do
    started = SystemsClock.monotonic_time()

    result =
      SalixStore.ReadScope.run(fn ->
        if SalixAgent.Fleet.server_running?(agent_id) do
          case do_consume(agent_id, source, owner, cached_progress) do
            {:error, {:agent_owner_remote, _node}} -> redirect(agent_id, source)
            result -> result
          end
        else
          redirect(agent_id, source)
        end
      end)

    Salix.Telemetry.emit_operation(
      "salix_agent",
      "conversation_log_consume",
      "salix",
      if(result == :redirected or match?({status, _} when status in [:done, :more], result),
        do: "ok",
        else: "error"
      ),
      SystemsClock.monotonic_time() - started
    )

    result
  end

  # A role actor may survive root Server passivation.
  # Forward the source hint so the current owner loads its own frontier and
  # applies its canonical-session fence. Never forward the old actor PID.
  defp redirect(agent_id, source) do
    with :ok <- AgentActor.notify_conversation(agent_id, source), do: :redirected
  end

  defp do_consume(agent_id, source, owner, cached_progress) do
    with adapter when is_atom(adapter) and not is_nil(adapter) <- adapter(),
         :ok <- adapter.prefetch(agent_id),
         {:ok, binding} <- adapter.binding(agent_id, source) do
      consume_binding(adapter, agent_id, source, owner, cached_progress, binding)
    else
      nil -> :done
      error -> error
    end
  end

  defp consume_binding(adapter, agent_id, source, owner, cached_progress, binding) do
    with {:ok, progress, runtime} <-
           current_progress(agent_id, binding, cached_progress, owner, source),
         {:ok, binding, messages} <- adapter.batch(binding, progress) do
      observe_source(binding, progress, messages)

      Enum.reduce_while(messages, {:done, {progress, runtime}}, fn message, _ ->
        with {:ok, entry} <-
               admit(
                 adapter,
                 agent_id,
                 source,
                 binding,
                 message,
                 owner,
                 runtime,
                 {3, retry_deadline()}
               ) do
          {:cont,
           {if(message["seq"] < binding.conversation["message_tail_seq"], do: :more, else: :done),
            {entry.conversation_source, runtime}}}
        else
          false -> {:halt, {:error, :conversation_source_retired}}
          error -> {:halt, error}
        end
      end)
    else
      {:error, :conversation_source_retired} -> retire_source(adapter, binding)
      error -> error
    end
  end

  # This task dies after the AgentReplyTask timeout, and a killed task neither
  # admits nor rejects the message: the source is retried with the same head
  # forever and every later message of the Conversation waits behind it. A
  # slow failure (a local-file import uses its whole 60 s read lease) therefore
  # retries only while the first quarter of that timeout lasts, leaving time
  # to reject the failed input. Version conflicts remain pending for recovery.
  defp retry_deadline,
    do:
      SystemsClock.monotonic_time(:millisecond) +
        div(SalixAgent.AgentReplyTask.timeout_ms(), 4)

  defp admit(adapter, agent, source, binding, message, owner, runtime, {attempts, retry_until}) do
    started = SystemsClock.monotonic_time(:millisecond)

    result =
      safe_admission(fn ->
        with {:ok, current} <- adapter.binding(agent, source),
             true <- same_binding?(binding, current),
             :ok <- SalixAgent.Control.ensure_not_stopped(agent),
             {:ok, entry} <- adapter.entry(binding, message),
             entry = stamp_input_time(entry),
             :ok <- wake(agent, stage(agent, entry, owner, binding, runtime)) do
          {:ok, entry}
        end
      end)

    fields =
      SalixAgent.DeliveryTelemetry.identity(
        agent,
        binding.session_id,
        message["source_message_id"]
      )
      |> Map.merge(%{
        attempt: 4 - attempts,
        conversation_seq: message["seq"],
        queue_age_ms: message_age(message),
        error_class: failure_class(result)
      })

    SalixAgent.DeliveryTelemetry.emit(
      :admission_attempt,
      admission_outcome(result),
      SystemsClock.monotonic_time(:millisecond) - started,
      fields
    )

    case result do
      {:ok, _} ->
        result

      false ->
        {:error, :conversation_source_retired}

      {:error, :conversation_source_retired} ->
        retire_source(adapter, binding)

      {:error, {:agent_owner_remote, _node}} ->
        result

      {:error, :source_busy} ->
        SalixAgent.InternalSessionActor.watch_source(agent, binding.session_id, owner, source)
        result

      {:error, :saturated} ->
        result

      # The source cannot give this input yet: its frontier stays, and the next drain asks again.
      {:error, {:source_unready, _}} ->
        result

      # Whether this agent runs on its Swarm's CMFT machine cannot be read
      # now. The input must neither run in the cloud nor be rejected: its
      # frontier stays, and the next drain asks again.
      {:error, reason} when reason in [:cmft_identity_unavailable, :cft_unavailable] ->
        result

      {:error, _, false} ->
        reject(adapter, agent, binding, message, result, owner, runtime, fields)

      _ ->
        if attempts > 1 and SystemsClock.monotonic_time(:millisecond) < retry_until do
          SystemsClock.sleep(100)
          retry = {attempts - 1, retry_until}
          admit(adapter, agent, source, binding, message, owner, runtime, retry)
        else
          case result do
            # A version conflict is not a failed input. Leave its frontier
            # unchanged so the next drain can retry with a fresh revision.
            {:error, {:stale_revision, _}} ->
              SalixAgent.DeliveryTelemetry.emit(:retry_exhausted, :stale_revision, 0, fields)
              result

            _ ->
              reject(adapter, agent, binding, message, result, owner, runtime, fields)
          end
        end
    end
  end

  defp message_age(%{"created_at" => at}) when is_integer(at),
    do: max(SystemsClock.system_time(:millisecond) - at, 0)

  defp message_age(_), do: nil

  defp admission_outcome({:ok, _}), do: :ok
  defp admission_outcome({:error, {:stale_revision, _}}), do: :stale_revision
  defp admission_outcome({:error, :source_busy}), do: :source_busy
  defp admission_outcome({:error, :saturated}), do: :saturated
  defp admission_outcome({:error, {:source_unready, _}}), do: :source_unready
  defp admission_outcome({:error, :conversation_source_retired}), do: :retired
  defp admission_outcome({:error, {:agent_owner_remote, _}}), do: :remote
  defp admission_outcome(_), do: :error

  defp retire_source(adapter, binding) do
    with :ok <- adapter.retire(binding), do: {:error, :conversation_source_retired}
  end

  defp safe_admission(fun) do
    fun.()
  rescue
    error -> {:error, {:input_failed, Exception.message(error)}}
  catch
    :exit, reason -> {:error, {:input_exit, reason}}
  end

  defp failure_class({:ok, _}), do: nil
  defp failure_class(false), do: "binding_changed"
  defp failure_class(result), do: SalixAgent.DeliveryTelemetry.error_class(result)

  # A failed input is recorded as rejected so later messages proceed. When
  # that record cannot be staged either, the source retries this message
  # forever; the diagnostic names the class of both failures.
  defp reject(adapter, agent, binding, message, reason, owner, runtime, fields) do
    result =
      with {:ok, entry} <- adapter.reject(binding, message, reason),
           :ok <- wake(agent, stage(agent, entry, owner, binding, runtime)),
           do: {:ok, entry}

    with {:ok, _} <- result do
      result
    else
      _ ->
        SalixAgent.DeliveryTelemetry.emit(
          :retry_exhausted,
          :error,
          0,
          Map.put(fields, :error_class, "reject:" <> (failure_class(result) || "unknown"))
        )

        result
    end
  end

  defp current_progress(agent, binding, cached, owner, source) do
    result = current_progress(agent, binding, cached)

    if result == {:error, :source_busy} do
      SalixAgent.InternalSessionActor.watch_source(agent, binding.session_id, owner, source)
    end

    result
  end

  defp current_progress(
         _agent,
         %{session_id: session_id},
         {%{"generation" => session_id} = progress, runtime}
       ),
       do: {:ok, progress, runtime}

  defp current_progress(agent, binding, _) do
    participant = binding.participant["participant_id"]

    case SalixAgent.InternalSessionActor.source_progress(agent, binding.session_id, participant) do
      {:ok, source} ->
        {:ok, source, :internal}

      :not_resident ->
        with {:ok, sources, runtime} <- progress(agent, binding.session_id),
             do: {:ok, sources[participant], runtime}

      error ->
        error
    end
  end

  defp same_binding?(left, right),
    do:
      left.conversation["conversation_id"] == right.conversation["conversation_id"] and
        left.participant["participant_id"] == right.participant["participant_id"] and
        left.start_seq == right.start_seq and left.session_id == right.session_id

  defp observe_source(binding, progress, messages) do
    seq =
      if is_map(progress), do: max(progress["seq"], binding.start_seq), else: binding.start_seq

    oldest =
      case messages do
        [%{"created_at" => at} | _] when is_integer(at) ->
          max(SystemsClock.system_time(:millisecond) - at, 0)

        _ ->
          0
      end

    Salix.Telemetry.emit_conversation_log_sample(
      max((binding.conversation["message_tail_seq"] || 0) - seq, 0),
      oldest
    )
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  # tla/salix/RpcDeliver.tla: SourceFrontierImpliesDurable maps to the Session CAS below
  # (for a CMFT input, to `InternalSessionStore.PG.commit_external_delivery/4`).
  defp stage(agent_id, entry, owner, binding, runtime) do
    started = SystemsClock.monotonic_time()
    entry = Map.put(entry, :activate_on_admission, true)

    result =
      SystemsObservability.Trace.with_span(
        :salix_conversation_admission,
        %{component: "salix_agent", surface: "salix"},
        fn ->
          if binding.agent["role"] == "router" and runtime == :internal do
            SessionDelivery.stage(agent_id, entry, router_owner: owner)
          else
            case AgentActor.stage_delivery(agent_id, entry) do
              {:ok, :committed, _targets} -> {:ok, :committed, []}
              result -> result
            end
          end
        end
      )

    Salix.Telemetry.emit_operation(
      "salix_agent",
      "conversation_log_admit",
      "salix",
      if(elem(result, 0) == :ok, do: "ok", else: "error"),
      SystemsClock.monotonic_time() - started
    )

    case result do
      {:error, :session_read_only} -> {:error, :conversation_source_retired}
      other -> other
    end
  end

  def progress(agent_id, session_id) do
    case InternalSessionStore.with_session(agent_id, session_id, fn session ->
           {:ok, InternalSession.conversation_sources(session), :internal}
         end) do
      {:ok, _sources, :internal} = progress ->
        progress

      {:error, :not_found} ->
        missing_session_progress(agent_id, session_id)

      {:error, :session_read_only} ->
        {:error, :conversation_source_retired}

      error ->
        error
    end
  end

  # Missing internal state does not make a retired Session writable.
  # Recovery uses this result too, so it must not wait for an impossible frontier.
  # A Session born without state (an external runtime, CMFT, took its
  # inputs) keeps the frontiers it took: no Conversation replays them when
  # the Session runs in the cloud again.
  defp missing_session_progress(agent_id, session_id) do
    case InternalSessionStore.birth(agent_id, session_id) do
      {:ok, kind} when kind in [:retired, :deleted] ->
        {:error, :conversation_source_retired}

      {:ok, :new} ->
        {:ok, %{}, :new}

      {:ok, :internal} ->
        with {:ok, sources} <- InternalSessionStore.load_session_sources(agent_id, session_id),
             do: {:ok, sources, :new}

      error ->
        error
    end
  end

  def reset_source(agent_id, old_session_id, new_session_id) do
    # Rotation copies internal frontiers. Retired history has no such frontier
    # and must not prevent an explicit switch to a fresh Session identity.
    case InternalSessionStore.with_session(agent_id, old_session_id, fn session ->
           {:ok, regenerate(InternalSession.conversation_sources(session), new_session_id)}
         end) do
      {:ok, _sources} = sources ->
        sources

      # A Session an external runtime (CMFT) alone fed keeps only its
      # frontiers: they carry over too, so the new Session replays nothing.
      {:error, :not_found} ->
        case InternalSessionStore.birth(agent_id, old_session_id) do
          {:ok, :internal} ->
            with {:ok, sources} <-
                   InternalSessionStore.load_session_sources(agent_id, old_session_id),
                 do: {:ok, regenerate(sources, new_session_id)}

          {:ok, _new_retired_or_deleted} ->
            {:ok, %{}}

          error ->
            error
        end

      {:error, :session_read_only} ->
        {:ok, %{}}

      error ->
        error
    end
  end

  defp regenerate(sources, session_id),
    do: Map.new(sources, fn {key, source} -> {key, Map.put(source, "generation", session_id)} end)

  # One task per Agent, with bounded coalesced hints and a bounded disposable cache.
  # Recovery uses authoritative Conversation directories if a hint is dropped.
  @pending_limit 64
  # Carry observations only into immediate consumption of this append. Queued
  # hints and every retry start fresh; source identity never contains authority.
  # A source held behind its own backoff timer (`hold/2`) ignores other hints:
  # the timer asks it again.
  def notify(data, source, scope) do
    if held?(data, source), do: data, else: do_notify(data, source, scope)
  end

  def notify(data, source) do
    if held?(data, source), do: data, else: do_notify(data, source)
  end

  defp do_notify(%{source_task: nil, source_pending: []} = data, source, {scope, sent_at}) do
    if Map.get(data, :switch_pending) == true or
         SystemsClock.monotonic_time(:millisecond) - sent_at > 50,
       do: do_notify(data, source),
       else: start(%{data | source_pending: [source]}, scope)
  end

  defp do_notify(data, source, _scope), do: do_notify(data, source)

  defp do_notify(data, %{group_id: _, conversation_id: _, participant_id: _} = source) do
    pending = data.source_pending

    pending =
      if source in pending or length(pending) >= @pending_limit,
        do: pending,
        else: pending ++ [source]

    start(%{data | source_pending: pending})
  end

  def start(data, scope \\ nil)

  def start(%{source_task: task} = data, _scope) when not is_nil(task), do: data
  def start(%{source_pending: []} = data, _scope), do: data

  def start(data, scope) do
    if Map.get(data, :switch_pending) do
      data
    else
      [source | rest] = data.source_pending
      owner = SystemsRuntime.Proc.self()
      # Bound here so the task captures these values, not the actor state.
      agent_id = data.agent_id
      progress = data.source_progress[source]

      case SalixAgent.AgentReplyTask.start({owner, {:conversation_consumed, source}}, fn ->
             SalixStore.ReadScope.run(scope || %{}, fn ->
               consume(agent_id, source, owner, progress)
             end)
           end) do
        {:ok, pid} ->
          %{
            data
            | source_task: {pid, SystemsRuntime.Proc.monitor(pid)},
              source_ref: source,
              source_pending: rest,
              source_result: nil
          }

        # The task pool is full: the source waits on its own timer, as an
        # unready one does, so repeated hints arm no extra timers.
        {:error, _} ->
          start(hold(%{data | source_pending: rest}, source))
      end
    end
  end

  def complete(data, result), do: %{data | source_result: result}

  def finish(data) do
    source = data.source_ref
    result = data.source_result
    data = %{data | source_task: nil, source_ref: nil, source_result: nil}

    case result do
      {status, progress} when status in [:done, :more] ->
        cache =
          if map_size(data.source_progress) >= @pending_limit,
            do: Map.delete(data.source_progress, data.source_progress |> Map.keys() |> hd()),
            else: data.source_progress

        data = %{data | source_progress: Map.put(cache, source, progress)} |> forget_retry(source)
        if status == :more, do: notify(data, source), else: start(data)

      {:error, reason} when reason in [:not_found, :conversation_source_retired] ->
        data |> forget_retry(source) |> start()

      :redirected ->
        %{data | source_progress: Map.delete(data.source_progress, source)}
        |> forget_retry(source)
        |> start()

      :done ->
        data |> forget_retry(source) |> start()

      # The source cannot give its head yet (a meeting recording held while
      # its Mac is away, for up to a day). Ask again on its own timer only:
      # a hint queued while this read ran is dropped with the rest.
      {:error, {:source_unready, _}} ->
        %{data | source_pending: List.delete(data.source_pending, source)}
        |> hold(source)
        |> start()

      _ ->
        SystemsClock.send_after(
          SystemsRuntime.Proc.self(),
          {:retry_conversation_source, source},
          5_000
        )

        data |> forget_retry(source) |> start()
    end
  end

  # An unready source is asked again on one timer, waiting 5 s, then 10 s,
  # then every 15 s; meanwhile other hints for it are ignored, and a Mac that
  # comes back is found within that wait. Recovery
  # (`SalixIM.ConversationSource.recover/1`) hints every unfinished source each
  # second, so without this one held recording was read about once a second
  # for hours. Any other outcome ends the hold.
  @hold_first_ms 5_000
  @hold_max_ms 15_000

  defp hold(data, source) do
    holds = Map.get(data, :source_retry, %{})

    delay =
      case Map.get(holds, source) do
        %{delay: last} -> min(last * 2, @hold_max_ms)
        _ -> @hold_first_ms
      end

    ref = SystemsRuntime.Proc.make_ref()

    SystemsClock.send_after(
      SystemsRuntime.Proc.self(),
      {:retry_conversation_source, source, ref},
      delay
    )

    Map.put(data, :source_retry, Map.put(holds, source, %{delay: delay, timer: ref}))
  end

  defp held?(data, source),
    do:
      match?(
        %{timer: ref} when is_reference(ref),
        Map.get(Map.get(data, :source_retry, %{}), source)
      )

  # A pending timer of a forgotten source finds no entry and is ignored.
  defp forget_retry(data, source),
    do: Map.put(data, :source_retry, Map.delete(Map.get(data, :source_retry, %{}), source))

  @doc "The hold timer `ref` for `source` fired: consume the source again."
  def retry_due(data, source, ref) do
    holds = Map.get(data, :source_retry, %{})

    case Map.get(holds, source) do
      %{timer: ^ref} = entry ->
        data
        |> Map.put(:source_retry, Map.put(holds, source, %{entry | timer: nil}))
        |> do_notify(source)

      _ ->
        data
    end
  end

  defp stamp_input_time(%{conversation_scan_only: true} = entry), do: entry

  defp stamp_input_time(entry),
    do: put_in(entry.payload[:input_time], SalixAgent.InputTime.capture(entry.payload))

  defp wake(agent_id, {:ok, :committed, targets}) do
    case AgentActor.wake_targets_after_commit(agent_id, targets) do
      {:error, _} = error -> error
      _ -> :ok
    end
  end

  defp wake(_, {:ok, status}) when status in [:duplicate, :ignored], do: :ok
  defp wake(_, error), do: error
end
