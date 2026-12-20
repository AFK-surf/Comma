defmodule SalixAgent.InternalSessionActor do
  require SystemsRuntime.Proc

  @moduledoc """
  Runtime owner for one internal agent session.

  The identity is `{agent_id, session_id}`. This process owns the internal
  runtime lifecycle for that single session: repair, handover, LLM turns, and
  async tool completions. The kernel's session driver (`session_step`,
  `VerifiedKernel.Session.Drive`) decides every step of that lifecycle; this
  process performs the effects the driver names. Durable persistence is
  `InternalSessionStore`; AgentServer only routes/wakes sessions. Recovery/rehome and the single
  logical activation fence are modeled in `tla/salix/SessionActivation.tla`.
  Legacy visible-reply obligation fields remain readable so rolling sessions
  can be retired without authoring a Conversation Message. Their historical
  semantic retry disposition is modeled in
  `tla/salix/VisibleReplyObligation.tla`.
  A manual handover runs as a control entry and its result binds to the
  control's source id (`Handover.commit_noop_result/4`). A handover makes no
  model call: it commits synchronously inside the driver step.
  Durable wake invalidation and the actor-owned level trigger are modeled in
  `tla/salix/SessionWakeNotification.tla`.
  """

  use SystemsRuntime.Server

  require Logger

  alias SalixAgent.{
    DependencyJob,
    Handover,
    InternalAgentRuntime,
    InternalSession,
    InternalSessionStore,
    PromptCacheKeepalive,
    Repair,
    Round,
    SessionActivity,
    SessionDriver,
    SessionToolExecution,
    TrajectoryEval,
    VisibleReply
  }

  alias SalixAgent.InternalSession.Recovery
  alias SalixAgent.InternalSessionStore.Revision

  require InternalSession

  @control_prefetch_join_ms 5_000

  defstruct [
    :agent_id,
    :session_id,
    wake_pending: false,
    process_scheduled: false,
    source_waiters: %{},
    direct_round_waiter: nil,
    pending_llm: nil,
    pending_async_tools: %{},
    pending_async_tool_commits: %{},
    session_checkpoint: nil,
    round_config_cache: %SalixAgent.RoundConfigCache{},
    prompt_cache_keepalive: %SalixAgent.PromptCacheKeepalive{},
    quick_cua: false,
    screen_idle_timer: nil,
    standing_memory_settled_seq: 0,
    # Start the round configuration build as soon as the actor is bound
    # (an actor born for a delivery), so it overlaps the delivery commit.
    prewarm_on_bind: false,
    # Control record read during the delivery commit for the processing
    # entry that follows it (the activation decision and the round both
    # consult it); joined once, then the entry's read scope serves it.
    control_prefetch: nil,
    durable_marked: false,
    llm_retry_timer: nil,
    session_retry_timer: nil,
    session_retry_attempt: 0,
    session_recovery: nil,
    admission_retry_timer: nil,
    # Model calls refused in a row because the Tenant's slots were taken;
    # the wait before the next ask grows with it.
    admission_refusals: 0,
    # Wall clock of the processing entry that led to the current
    # activation; handed to Round.run so the `activation` phase fact can
    # cover repair + activation read + materialization + config rebuild.
    activation_started_ms: nil,
    # The owner's resident revision. This actor is the only writer of its
    # session, so the revision it last read or committed is the session
    # until it commits again; it is read from the store only when there is
    # none (actor start, a foreign write surfacing as a CAS conflict, a path
    # that wrote through the plain store API and forgot it).
    revision: nil,
    # Supervisor of this session's outbound SSH sessions, started on the
    # first ssh.open and linked to this actor (`SalixAgent.SSH.Sessions`).
    ssh_sessions: nil,
    # Message id boundary whose replayed Vertex AI Anthropic thinking blocks
    # were invalidated (`thinking_signature_invalid`) during the current turn.
    # Assistant messages at or before this id omit replayed thinking on later
    # rounds of the turn; newly generated assistant turns after it still replay.
    thinking_replay_after: nil
  ]

  @type t :: %__MODULE__{}
  @session_retry_base_ms 100
  @session_retry_max_ms 5_000

  # ---- API ----

  def child_spec(opts) do
    agent_id = Keyword.fetch!(opts, :agent_id)
    session_id = Keyword.fetch!(opts, :session_id)

    %{
      id: {__MODULE__, agent_id, session_id},
      start: {__MODULE__, :start_link, [opts]},
      restart: :transient,
      type: :worker
    }
  end

  # The actor names itself in `init/1`, after residency admits it: a `via`
  # name would make it discoverable before then, and a command routed to it
  # in that gap would be refused as if the actor were retiring.
  def start_link(opts) do
    _ = Keyword.fetch!(opts, :agent_id)
    _ = Keyword.fetch!(opts, :session_id)
    SystemsRuntime.Server.start_link(__MODULE__, opts)
  end

  def wake(agent_id, session_id) do
    case SystemsRuntime.Registry.lookup(SalixAgent.Registry, key(agent_id, session_id)) do
      [{pid, _}] ->
        SalixAgent.SessionResidency.cast(pid, :wake)

      [] ->
        {:error, :not_running}
    end
  end

  def running?(agent_id, session_id),
    do: SystemsRuntime.Registry.lookup(SalixAgent.Registry, key(agent_id, session_id)) != []

  @doc """
  Whether a resident actor here holds a revision it read from or committed
  to the internal store: proof of the session's birth store that needs no
  probe. A registered actor whose session is still being created is not.
  """
  def resident_durable?(agent_id, session_id) do
    case SystemsRuntime.Registry.lookup(SalixAgent.Registry, key(agent_id, session_id)) do
      [{_pid, %{durable: true}}] -> true
      _ -> false
    end
  end

  @doc """
  Tells the Session's resident actor here, if any, that the store took a
  write of this Session past it (an external runtime's input,
  `InternalSessionStore.commit_external_delivery/4`): it drops the revision
  it holds and reads the Session again. Starts no actor.
  """
  def written_elsewhere(agent_id, session_id) do
    case SystemsRuntime.Registry.lookup(SalixAgent.Registry, key(agent_id, session_id)) do
      [{pid, _}] -> SystemsRuntime.Proc.send(pid, {:session_written_elsewhere, session_id})
      [] -> :ok
    end

    :ok
  end

  # Called on the Agent owner. Never wait for the session actor here. It
  # can itself be waiting for the Conversation owner that closed the Task.
  @doc false
  def release_quick_cua(agent_id, session_id) do
    case SystemsRuntime.Registry.lookup(SalixAgent.Registry, key(agent_id, session_id)) do
      [{pid, _}] -> SystemsRuntime.Proc.send(pid, :quick_cua_closed)
      [] -> :ok
    end

    SalixAgent.DirectScreenComputerUse.release_session(agent_id, session_id, [])
  end

  @doc false
  def watch_source(agent_id, session_id, owner, source)
      when SystemsRuntime.Proc.is_process(owner) do
    case SystemsRuntime.Registry.lookup(SalixAgent.Registry, key(agent_id, session_id)) do
      [{pid, _}] -> SystemsRuntime.Server.cast(pid, {:watch_source, owner, source})
      [] -> :ok
    end
  end

  @doc false
  def activity_snapshot(agent_id, session_id) do
    systems_self = SystemsRuntime.Proc.self()

    case SystemsRuntime.Registry.lookup(SalixAgent.Registry, key(agent_id, session_id)) do
      [{pid, _}] when pid != systems_self ->
        case SalixAgent.SessionResidency.call(pid, :activity_snapshot, 5_000) do
          {:error, :session_actor_retiring} -> :not_resident
          result -> result
        end

      [{_self, _}] ->
        {:error, :session_activity_busy}

      [] ->
        :not_resident
    end
  catch
    :exit, {:timeout, _} -> {:error, :session_activity_busy}
    :exit, _ -> :not_resident
  end

  @doc false
  def source_progress(agent_id, session_id, participant_id) do
    systems_self = SystemsRuntime.Proc.self()

    case SystemsRuntime.Registry.lookup(SalixAgent.Registry, key(agent_id, session_id)) do
      [{pid, _}] when pid != systems_self ->
        SalixAgent.SessionResidency.call(pid, {:source_progress, participant_id}, 1_000)

      _ ->
        :not_resident
    end
  catch
    :exit, {:timeout, _} -> {:error, :source_busy}
    :exit, _ -> :not_resident
  end

  def owner?(agent_id, session_id) when is_binary(agent_id) and is_binary(session_id) do
    systems_self = SystemsRuntime.Proc.self()

    case SystemsRuntime.Registry.lookup(SalixAgent.Registry, key(agent_id, session_id)) do
      [{pid, _}] when pid == systems_self -> true
      _ -> false
    end
  end

  @doc """
  True while the actor holds in-flight work (pending LLM/compaction/async
  tools, or a scheduled process pass). A call timeout means the actor is
  mid-work (e.g. an inline round) and counts as busy; a dead actor does not.
  Used by the root Server's lease keep-alive gate.
  """
  @spec busy?(pid(), timeout()) :: boolean()
  def busy?(pid, timeout \\ 100) when SystemsRuntime.Proc.is_process(pid) do
    SystemsClock.call(pid, :busy?, timeout)
  catch
    :exit, {:timeout, _} -> true
    :exit, _ -> false
  end

  def run_round(pid, context, opts, timeout \\ :infinity)
      when SystemsRuntime.Proc.is_process(pid) and is_map(context) and is_list(opts) do
    SalixAgent.SessionResidency.call(
      pid,
      {:run_round, SystemsObservability.Context.capture(), context, opts},
      timeout
    )
  end

  def compact_session(pid, mode, context, opts, timeout \\ :infinity)
      when SystemsRuntime.Proc.is_process(pid) and mode in [:handover, :clear, :maybe_compact] and
             is_map(context) and
             is_list(opts) do
    SalixAgent.SessionResidency.call(pid, {:compact_session, mode, context, opts}, timeout)
  end

  def commit_tool_results(pid, context, pending, results, timeout \\ :infinity)
      when SystemsRuntime.Proc.is_process(pid) and is_map(context) and is_map(pending) and
             is_list(results) do
    SalixAgent.SessionResidency.call(
      pid,
      {:commit_tool_results, context, pending, results},
      timeout
    )
  end

  def execute_tool(pid, tool_name, attrs, timeout \\ :infinity, source_message_ids \\ [])
      when SystemsRuntime.Proc.is_process(pid) and is_binary(tool_name) and is_map(attrs) and
             is_list(source_message_ids) do
    SalixAgent.SessionResidency.call(
      pid,
      {:execute_tool, tool_name, attrs, source_message_ids},
      timeout
    )
  end

  @doc """
  Commits the Session events of a tool run outside the Session
  (`SalixAgent.ExternalToolCall`) on the owner's resident revision, as a
  Session tool call commits its own.
  """
  def commit_external_tool_events(pid, events, timeout \\ :infinity)
      when SystemsRuntime.Proc.is_process(pid) and is_list(events) do
    SalixAgent.SessionResidency.call(pid, {:commit_external_tool_events, events}, timeout)
  end

  def complete_async_tool_call(pid, tool_call_id, result, meta, timeout \\ :infinity)
      when SystemsRuntime.Proc.is_process(pid) and is_binary(tool_call_id) and is_map(result) and
             is_map(meta) do
    SalixAgent.SessionResidency.call(
      pid,
      {:complete_async_tool_call, tool_call_id, result, meta},
      timeout
    )
  end

  def update_async_tool_call_progress(pid, tool_call_id, progress, timeout \\ :infinity)
      when SystemsRuntime.Proc.is_process(pid) and is_binary(tool_call_id) and is_map(progress) do
    SalixAgent.SessionResidency.call(
      pid,
      {:update_async_tool_call_progress, tool_call_id, progress},
      timeout
    )
  end

  def stage_delivery(pid, entry, timeout \\ :infinity)
      when SystemsRuntime.Proc.is_process(pid) and is_map(entry) do
    SalixAgent.SessionResidency.call(
      pid,
      {:stage_delivery, entry, SalixStore.ReadScope.capture()},
      timeout
    )
  end

  def stage_delivery_in_owner(agent_id, session_id, entry)
      when is_binary(agent_id) and is_binary(session_id) and is_map(entry) do
    with_session_owner(agent_id, session_id, fn ->
      commit_inbound_delivery(agent_id, session_id, entry)
    end)
  end

  def stage_wait_timeout(pid, entry, timeout \\ :infinity)
      when SystemsRuntime.Proc.is_process(pid) and is_map(entry) do
    SalixAgent.SessionResidency.call(pid, {:stage_wait_timeout, entry}, timeout)
  end

  def stage_wait_timeout_in_owner(agent_id, session_id, entry)
      when is_binary(agent_id) and is_binary(session_id) and is_map(entry) do
    with_session_owner(agent_id, session_id, fn ->
      commit_inbound_wait_timeout(agent_id, session_id, entry)
    end)
  end

  def stage_control(pid, entry, timeout \\ :infinity)
      when SystemsRuntime.Proc.is_process(pid) and is_map(entry) do
    SalixAgent.SessionResidency.call(pid, {:stage_control, entry}, timeout)
  end

  def stage_control_in_owner(agent_id, session_id, entry)
      when is_binary(agent_id) and is_binary(session_id) and is_map(entry) do
    with_session_owner(agent_id, session_id, fn ->
      result = commit_control_delivery(agent_id, session_id, entry)
      notify_control_result(result, agent_id, session_id)
    end)
  end

  def fork_session(pid, source_session_id, target_session_id, attrs, timeout \\ :infinity)
      when SystemsRuntime.Proc.is_process(pid) and is_binary(source_session_id) and
             is_binary(target_session_id) and
             is_map(attrs) do
    SalixAgent.SessionResidency.call(
      pid,
      {:fork_session, source_session_id, target_session_id, attrs},
      timeout
    )
  end

  def fork_session_in_owner(agent_id, source_session_id, target_session_id, attrs)
      when is_binary(agent_id) and is_binary(source_session_id) and is_binary(target_session_id) and
             is_map(attrs) do
    with_session_owner(agent_id, target_session_id, fn ->
      result = fork_internal_session(agent_id, source_session_id, target_session_id, attrs)
      notify_session_result(result, agent_id, target_session_id)
    end)
  end

  def seed_session(pid, source_session, target_session_id, attrs, timeout \\ :infinity)
      when SystemsRuntime.Proc.is_process(pid) and is_binary(target_session_id) and is_map(attrs) do
    SalixAgent.SessionResidency.call(
      pid,
      {:seed_session, source_session, target_session_id, attrs},
      timeout
    )
  end

  def seed_session_in_owner(agent_id, source_session, target_session_id, attrs)
      when is_binary(agent_id) and is_binary(target_session_id) and is_map(attrs) do
    with_session_owner(agent_id, target_session_id, fn ->
      result = seed_internal_session(agent_id, source_session, target_session_id, attrs)
      notify_session_result(result, agent_id, target_session_id)
    end)
  end

  def seed_transcript(pid, event, timeout \\ :infinity)
      when SystemsRuntime.Proc.is_process(pid) and is_map(event) do
    SalixAgent.SessionResidency.call(pid, {:seed_transcript, event}, timeout)
  end

  @doc """
  Ends external-runtime turns with the kernel's own `ack`, never while the
  Session is busy or holds input that would wake the cloud loop. `bound` is
  `%{before_ms: ms}`: acknowledge the input delivered before `ms` (a
  finished turn's).
  """
  def ack_external_input(pid, bound, timeout \\ :infinity)
      when SystemsRuntime.Proc.is_process(pid) and is_map(bound),
      do: SalixAgent.SessionResidency.call(pid, {:ack_external_input, bound}, timeout)

  @doc """
  The visible-reply scope of the Session's current unacknowledged input and
  its source ids, from the owner's resident revision: `{:ok, ids, scope}`, or
  `:none` without such input.
  """
  def external_reply_scope(pid, timeout \\ :infinity) when SystemsRuntime.Proc.is_process(pid),
    do: SalixAgent.SessionResidency.call(pid, :external_reply_scope, timeout)

  @doc """
  The Session's round context (`SalixAgent.RoundConfig.round_session_context/1`)
  and the current-turn trusted origins of `source_ids`, from the owner's
  resident revision: `{:ok, context, origins}`.
  """
  def session_context(pid, source_ids, timeout \\ :infinity)
      when SystemsRuntime.Proc.is_process(pid) and is_list(source_ids),
      do: SalixAgent.SessionResidency.call(pid, {:session_context, source_ids}, timeout)

  def seed_transcript_in_owner(agent_id, session_id, event)
      when is_binary(agent_id) and is_binary(session_id) and is_map(event) do
    with_session_owner(agent_id, session_id, fn ->
      result = commit_transcript_seed(agent_id, session_id, event)
      notify_session_result(result, agent_id, session_id)
    end)
  end

  def key(agent_id, session_id), do: {:internal_session, agent_id, session_id}

  defp with_session_owner(agent_id, session_id, fun) do
    systems_self = SystemsRuntime.Proc.self()

    case SystemsRuntime.Registry.lookup(SalixAgent.Registry, key(agent_id, session_id)) do
      [{pid, _}] when pid == systems_self -> fun.()
      _ -> {:error, :not_session_owner}
    end
  end

  defp ensure_actor_target(%__MODULE__{session_id: session_id}, session_id), do: :ok

  defp ensure_actor_target(%__MODULE__{session_id: current}, target),
    do: {:error, {:session_actor_target_mismatch, current, target}}

  defp ensure_context_target(%__MODULE__{agent_id: agent_id, session_id: session_id}, %{
         agent_id: agent_id,
         session_id: session_id
       }),
       do: :ok

  defp ensure_context_target(%__MODULE__{agent_id: agent_id, session_id: session_id}, context),
    do:
      {:error,
       {:session_actor_context_mismatch, %{agent_id: agent_id, session_id: session_id},
        %{agent_id: context[:agent_id], session_id: context[:session_id]}}}

  # Direct run_round is an operator/test entrypoint. It must not bypass
  # activation repair; process-local background tool work is recovered
  # here before normal activation decides whether a round should run.
  defp ensure_direct_round_ready(session) when InternalSession.is_session(session) do
    case Repair.plan_session(session) do
      {:error, _} = error ->
        error

      {[], _next} ->
        InternalSession.query(session, :direct_round_ready)

      {_events, _next} ->
        {:error, :activation_required}
    end
  end

  # ---- GenServer ----

  @impl true
  def init(opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    agent_id = Keyword.fetch!(opts, :agent_id)

    with true <- SalixStore.Ids.valid_session_id?(session_id) || :invalid_session_id,
         :ok <- register_resident(agent_id, session_id) do
      data = %__MODULE__{
        agent_id: agent_id,
        session_id: session_id,
        prewarm_on_bind: Keyword.get(opts, :prewarm_round_config, false) == true
      }

      data =
        if Keyword.get(opts, :process_on_init, true) do
          request_process(data)
        else
          data
        end

      # Generation binding is this actor's FIRST act, before any queued
      # command — see handle_continue. Doing it in a continue (not inline
      # here) keeps a mid-claim wait out of the shared FleetSup supervisor,
      # which blocks in start_child until init returns.
      {:ok, data, {:continue, :bind_runtime_generation}}
    else
      reason -> {:stop, reason}
    end
  end

  # Residency admits the actor before its name makes it discoverable, so a
  # caller that finds it can always pin it.
  defp register_resident(agent_id, session_id) do
    :ok = SalixAgent.SessionResidency.register(SystemsRuntime.Proc.self())

    case SystemsRuntime.Registry.register(SalixAgent.Registry, key(agent_id, session_id), nil) do
      {:ok, _owner} ->
        :ok

      {:error, {:already_registered, pid}} ->
        SalixAgent.SessionResidency.unregister(SystemsRuntime.Proc.self())
        {:already_started, pid}
    end
  end

  # Freeze the ownership epoch this actor runs under into its Registry
  # value: fencing admission for this actor's commits compares against this
  # immutable actor-scoped epoch, so a later re-claim on the same node can
  # never launder a stale in-flight actor's writes as the new epoch's
  # (rollout-concurrent-runner-fencing D2/D3.1). Running the binding as the
  # actor's own first act makes EVERY creation path a participant in the
  # lifecycle contract, including a supervisor restart that bypasses Fleet.
  # A registered Server must finish startup before the actor binds its epoch.
  # If startup exceeds the existing wait budget, this actor stops without
  # accepting commands. Without a Server, it keeps the existing lazy binding.
  @impl true
  def handle_continue(:bind_runtime_generation, data) do
    # The session read needs no epoch and the delivery commit needs the
    # session anyway; reading it before the claim wait lets the round
    # configuration build overlap the Server's claim.
    data = maybe_prewarm_on_bind(data)

    case SalixAgent.Fleet.await_ownership_installed(data.agent_id) do
      :ok -> bind_runtime_generation(data)
      {:error, reason} -> {:stop, {:shutdown, reason}, data}
    end
  end

  defp bind_runtime_generation(data) do
    case SalixAgent.OwnershipCell.fetch(data.agent_id) do
      {:ok, epoch} ->
        _ =
          SystemsRuntime.Registry.update_value(
            SalixAgent.Registry,
            key(data.agent_id, data.session_id),
            fn
              value when is_map(value) -> Map.put(value, :runtime_epoch, epoch)
              _other -> %{runtime_epoch: epoch}
            end
          )

      _ ->
        :ok
    end

    {:noreply, data}
  end

  # The session read here is the one the delivery commit needs anyway; it
  # moves ahead of the stage so the configuration build starts earlier.
  defp maybe_prewarm_on_bind(%{prewarm_on_bind: true} = data) do
    data = %{data | prewarm_on_bind: false}

    case owned_revision(data) do
      {:ok, _revision, data} -> prewarm_round_config({:ok, :committed}, data)
      _absent_or_failed -> data
    end
  end

  defp maybe_prewarm_on_bind(data), do: data

  @impl true
  def handle_cast({:watch_source, owner, source}, data) do
    # Match the consumer's 64-source bound. Lost hints retain its recovery timer.
    waiters =
      if map_size(data.source_waiters) < 64,
        do: Map.put(data.source_waiters, {owner, source}, true),
        else: data.source_waiters

    noreply(%{data | source_waiters: waiters})
  end

  def handle_cast(:wake, data) do
    noreply(data |> cancel_prompt_cache_keepalive() |> request_process())
  end

  @impl true
  def handle_call({:ssh_start, spec}, _from, data) do
    {result, supervisor} = SalixAgent.SSH.Sessions.start(data.ssh_sessions, spec)
    reply(result, %{data | ssh_sessions: supervisor})
  end

  def handle_call({:execute_tool, tool_name, attrs}, from, data) do
    handle_call({:execute_tool, tool_name, attrs, []}, from, data)
  end

  def handle_call({:execute_tool, tool_name, attrs, source_message_ids}, _from, data),
    do: execute_tool_call(tool_name, attrs, source_message_ids, data)

  def handle_call({:commit_external_tool_events, events}, _from, data) do
    with {:ok, revision, data} <- owned_or_born_revision(data) do
      case commit_tool_events(data, revision, events) do
        {:ok, data} -> reply({:ok, :committed}, data)
        {:error, reason, data} -> reply({:error, reason}, data)
      end
    else
      {:error, _} = error -> reply(error, forget(data))
    end
  end

  def handle_call({:complete_async_tool_call, tool_call_id, result, meta}, _from, data) do
    with {:ok, revision, data} <- owned_revision(data),
         {:running, call} <- completion_target(revision.state, tool_call_id),
         {:ok, events, response, pending, observed_result} <-
           SessionToolExecution.complete_surface(
             data.agent_id,
             data.session_id,
             :internal,
             call,
             tool_call_id,
             result,
             meta
           ),
         {:ok, committed} <-
           commit_revision_events(data.agent_id, data.session_id, revision, events) do
      data = retain(data, committed)

      data =
        if terminal_async_call?(committed.state, tool_call_id) do
          retire_terminal_async_tool_owners(data, tool_call_id)
        else
          data
        end

      SessionToolExecution.emit_surface(
        data.agent_id,
        data.session_id,
        tool_call_id,
        observed_result,
        Map.merge(meta, pending)
      )

      data = if completion_activates?(pending), do: request_process(data), else: data
      reply({:ok, response}, data)
    else
      :already_resolved ->
        data = retire_terminal_async_tool_owners(data, tool_call_id)

        reply(
          {:ok,
           %{
             "status" => "resolved",
             "tool_call_id" => tool_call_id,
             "message" => "async tool call is already resolved"
           }},
          data
        )

      :unknown ->
        reply({:error, :not_found}, data)

      {:error, _} = error ->
        reply(error, forget(data))
    end
  end

  def handle_call(:activity_snapshot, _from, data) do
    result =
      case data.revision do
        %Revision{revision: revision_number} = revision when not is_nil(revision_number) ->
          # Pending transitions are private working state. Status exposes only
          # the committed baseline retained by this owner.
          baseline = InternalSessionStore.revision_baseline(revision)

          {:ok,
           SalixAgent.InternalAgentRuntime.project_session_activity(
             data.agent_id,
             baseline.state
           )}

        _ ->
          :not_resident
      end

    {:reply, result, data, :infinity}
  end

  def handle_call({:source_progress, participant_id}, _from, data) do
    result =
      cond do
        source_admission_blocked?(data) ->
          observe_admission_blocked(data)
          {:error, :source_busy}

        match?(%Revision{pending: nil}, data.revision) ->
          {:ok, InternalSession.conversation_sources(data.revision.state)[participant_id]}

        true ->
          :not_resident
      end

    {:reply, result, data, :infinity}
  end

  def handle_call(:busy?, _from, data) do
    # Strictly side-effect-free: the probe must observe, never perturb — in
    # particular it must not run maybe_schedule_process/1 and inject extra
    # :process passes into a working actor.
    {:reply, not idle?(data), data, :infinity}
  end

  def handle_call({:update_async_tool_call_progress, tool_call_id, progress}, _from, data) do
    event = async_tool_call_progress_event(data.session_id, tool_call_id, progress)

    with {:ok, revision, data} <- owned_revision(data),
         {:ok, committed} <-
           commit_revision_events(data.agent_id, data.session_id, revision, [event]) do
      reply(
        {:ok, %{"status" => "updated", "tool_call_id" => tool_call_id}},
        retain(data, committed)
      )
    else
      {:error, reason} ->
        reply({:error, reason}, forget(data))
    end
  end

  def handle_call(
        {:run_round, _observability_context, _context, _opts},
        _from,
        %{pending_llm: %{} = _pending} = data
      ) do
    reply({:error, :session_busy}, data)
  end

  def handle_call(
        {:run_round, _observability_context, _context, _opts},
        _from,
        %{pending_async_tools: pending} = data
      )
      when map_size(pending) > 0 do
    reply({:error, :session_has_background_tool_work}, data)
  end

  def handle_call(
        {:run_round, _observability_context, _context, _opts},
        _from,
        %{pending_async_tool_commits: pending} = data
      )
      when map_size(pending) > 0 do
    reply({:error, :session_has_background_tool_work}, data)
  end

  def handle_call({:run_round, observability_context, context, opts}, from, data) do
    await_completion? =
      Keyword.get(opts, :__round_run_delegate__, false) or
        Keyword.get(opts, :__round_run_await_completion__, false)

    {result, data} =
      SystemsObservability.Context.run(observability_context, fn ->
        with :ok <- ensure_context_target(data, context),
             {:ok, revision, data} <- owned_revision(data),
             :ok <- ensure_direct_round_ready(revision.state),
             {:ok, data, revision} <- prepare_session_activation(data, revision) do
          direct_round(data, revision, context, opts)
        else
          {:error, reason, next_data} -> {{:error, reason}, forget(next_data)}
          {:error, _} = error -> {error, forget(data)}
        end
      end)

    case {await_completion?, result} do
      {true, {:ok, _context, {:llm_pending, _pending}}} ->
        data = %{data | direct_round_waiter: from}
        {:noreply, data, :infinity}

      _other ->
        reply(result, data)
    end
  end

  def handle_call({:compact_session, mode, context, opts}, from, data) do
    case ensure_context_target(data, context) do
      :ok ->
        context = with_owned_revision(context, data)

        noreply(start_handover(data, mode, context, opts, {:reply, from}))

      {:error, _} = error ->
        reply(error, data)
    end
  end

  def handle_call({:commit_tool_results, context, pending, results}, _from, data) do
    with :ok <- ensure_context_target(data, context),
         :ok <- ensure_actor_target(data, pending.session_id),
         {:ok, revision, data} <- resident_or_new(data) do
      # The caller's context is data from another process; the owner's
      # resident revision is the session the results commit against.
      {host, event} = Round.results_host(Map.put(context, :revision, revision), pending, results)

      case data |> driven(revision, :results, %{host: host}) |> run({:loop, nil, event}) do
        {{:loop_end, {:stop, outcome}}, ctx, _driver} ->
          result = Round.round_result(ctx.host, outcome)
          reply(result, retain(ctx.data, ctx.rev))

        {{:round_failure, reason}, ctx, _driver} ->
          reply({:error, reason}, forget(ctx.data))
      end
    else
      {:error, _} = error -> reply(error, forget(data))
    end
  end

  def handle_call({:stage_delivery, entry, read_scope}, from, data) do
    SalixStore.ReadScope.run(read_scope || %{}, fn ->
      handle_call({:stage_delivery, entry}, from, data)
    end)
  end

  def handle_call(
        {:stage_delivery, %{activate_on_admission: true, conversation_source: source} = entry},
        _from,
        data
      )
      when is_map(source) do
    data = cancel_prompt_cache_keepalive(data)

    {result, data} =
      SalixStore.ReadScope.run(fn ->
        # The previous round can still be active when the closing delivery arrives.
        unless match?(%{payload: %{trusted_origin: %{"quick_cua_closed" => true}}}, entry),
          do: prefetch_round_refresh(data)

        admit_conversation(data, entry)
      end)

    reply(result, data)
  end

  def handle_call({:stage_delivery, entry}, _from, data) do
    data = data |> cancel_prompt_cache_keepalive() |> start_control_prefetch()
    {result, data} = SalixStore.ReadScope.run(fn -> commit_inbound_delivery(data, entry) end)
    reply(result, prewarm_round_config(result, data))
  end

  # The paths below write through the plain store API; the next processing
  # entry reads what they left behind.
  def handle_call({:stage_wait_timeout, entry}, _from, data) do
    data = cancel_prompt_cache_keepalive(data)
    reply(commit_inbound_wait_timeout(data.agent_id, data.session_id, entry), forget(data))
  end

  def handle_call({:stage_control, entry}, _from, data) do
    data = cancel_prompt_cache_keepalive(data)
    result = commit_control_delivery(data.agent_id, data.session_id, entry)
    result = notify_control_result(result, data.agent_id, data.session_id)

    reply(result, forget(data))
  end

  def handle_call({:fork_session, source_session_id, target_session_id, attrs}, _from, data) do
    result =
      with :ok <- ensure_actor_target(data, target_session_id) do
        fork_internal_session(data.agent_id, source_session_id, target_session_id, attrs)
      end

    result = notify_session_result(result, data.agent_id, target_session_id)

    reply(result, forget(data))
  end

  def handle_call({:seed_session, source_session, target_session_id, attrs}, _from, data) do
    result =
      with :ok <- ensure_actor_target(data, target_session_id) do
        seed_internal_session(data.agent_id, source_session, target_session_id, attrs)
      end

    result = notify_session_result(result, data.agent_id, target_session_id)

    reply(result, forget(data))
  end

  def handle_call({:session_context, source_ids}, _from, data) do
    case owned_revision(data) do
      {:ok, revision, data} ->
        session = revision.state

        origins =
          if source_ids == [],
            do: [],
            else: InternalSession.current_turn_trusted_origins(session, source_ids)

        reply({:ok, SalixAgent.RoundConfig.round_session_context(session), origins}, data)

      {:error, _} = error ->
        reply(error, forget(data))
    end
  end

  def handle_call(:external_reply_scope, _from, data) do
    case owned_revision(data) do
      {:ok, revision, data} ->
        session = revision.state

        result =
          with ids when is_list(ids) and ids != [] <-
                 SalixAgent.VisibleReplyScope.current_source_message_ids(session),
               {:ok, scope} <- SalixAgent.VisibleReplyScope.derive(session, ids) do
            {:ok, ids, scope}
          else
            _ -> :none
          end

        reply(result, data)

      {:error, _} = error ->
        reply(error, forget(data))
    end
  end

  def handle_call({:ack_external_input, bound}, _from, data) do
    {result, data} = settle_external_input(data, [{:ack, bound}, :handover])
    reply(result, data)
  end

  def handle_call({:seed_transcript, event}, _from, data) do
    result =
      with :ok <- ensure_actor_target(data, event["session_id"] || event[:session_id]) do
        commit_transcript_seed(data.agent_id, data.session_id, event)
      end

    result = notify_session_result(result, data.agent_id, data.session_id)

    reply(result, data |> cancel_prompt_cache_keepalive() |> forget())
  end

  @impl true
  def handle_info({ref, result}, %{round_config_cache: %{task: %Task{ref: ref}}} = data) do
    cache = SalixAgent.RoundConfigCache.completed(data.round_config_cache, ref, result)
    noreply(%{data | round_config_cache: cache})
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{round_config_cache: %{task: %Task{ref: ref}}} = data
      ) do
    cache = SalixAgent.RoundConfigCache.down(data.round_config_cache, ref, reason)
    noreply(%{data | round_config_cache: cache})
  end

  # One processing entry resolves the agent's control record at the
  # activation decision, the round configuration and the catalog; the read
  # scope serves those from one read.
  def handle_info({ref, result}, %{control_prefetch: %Task{ref: ref}} = data) do
    SystemsRuntime.Proc.demonitor(ref, [:flush])
    noreply(%{data | control_prefetch: {:done, result}})
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{control_prefetch: %Task{ref: ref}} = data
      ),
      do: noreply(%{data | control_prefetch: nil})

  def handle_info(:quick_cua_closed, data) do
    noreply(cancel_screen_idle(%{data | quick_cua: :closed}))
  end

  def handle_info({:screen_idle, token}, %{screen_idle_timer: {token, _}} = data) do
    data = %{data | screen_idle_timer: nil}
    noreply(if direct_screen_quiescent?(data), do: release_direct_screen(data), else: data)
  end

  def handle_info(:process, data) do
    data = %{data | process_scheduled: false, wake_pending: true}
    {seed, data} = join_control_prefetch(data)
    noreply(SalixStore.ReadScope.run(seed, fn -> maybe_process_session(data) end))
  end

  def handle_info(
        {:session_retry, token},
        %{session_retry_timer: {token, _timer_ref}} = data
      ) do
    data = %{data | session_retry_timer: nil}
    noreply(request_process(data))
  end

  # Both the retry deadline and a released slot are hints. The normal
  # processing path still checks ownership, recovery, and model admission.
  def handle_info(
        {event, token},
        %{admission_retry_timer: {token, _timer_ref}} = data
      )
      when event in [:admission_retry, :dependency_capacity_available] do
    noreply(data |> cancel_admission_retry() |> request_process())
  end

  def handle_info({event, _token}, data)
      when event in [:admission_retry, :dependency_capacity_available],
      do: noreply(data)

  # Another local process wrote this session through the store; the resident
  # revision is behind it, so the next processing entry reads.
  def handle_info({:session_written_elsewhere, _session_id}, data),
    do: noreply(data |> cancel_prompt_cache_keepalive() |> forget())

  def handle_info({:retry_async_tool_commit, ref, pending, result, attempts}, data) do
    retained = Map.get(data.pending_async_tool_commits, ref)

    data =
      case {retained, attempts} do
        {%{pending: retained_pending, result: retained_result}, _} ->
          do_commit_async_tool_result(data, ref, retained_pending, retained_result, attempts)

        {nil, 0} ->
          data
          |> retain_async_tool_terminal(ref, pending, result)
          |> do_commit_async_tool_result(
            ref,
            retire_dependency_identity(pending),
            result,
            attempts
          )

        _ ->
          data
      end

    noreply(data)
  end

  def handle_info({:run_session_compact, entry}, data) do
    context = runtime_context(data)
    opts = [result_source_message_id: inbound_source_message_id(entry)]
    mode = if control_mode(entry) == "clear", do: :clear, else: :handover

    noreply(start_handover(data, mode, context, opts, {:control, entry}))
  end

  def handle_info(:residency_evict, data) do
    # The owner closes admission before checking the mailbox. An admitted call
    # holds a pin; a cast is either queued or still pinned during enqueue.
    if SalixAgent.SessionResidency.eviction_allowed?() and idle?(data) and
         SalixAgent.SessionResidency.close(SystemsRuntime.Proc.self()) do
      case SystemsRuntime.Proc.info(SystemsRuntime.Proc.self(), :message_queue_len) do
        {:message_queue_len, 0} ->
          SalixAgent.SessionResidency.evicted()
          {:stop, :normal, data}

        _ ->
          SalixAgent.SessionResidency.reopen(SystemsRuntime.Proc.self())
          {:noreply, data}
      end
    else
      {:noreply, data}
    end
  end

  def handle_info({:llm_retry, token}, %{llm_retry_timer: {token, _}} = data) do
    noreply(request_process(%{data | llm_retry_timer: nil}))
  end

  def handle_info({:llm_retry, _stale_token}, data), do: noreply(data)

  def handle_info({:prompt_cache_keepalive_ping, token}, data) do
    keepalive =
      PromptCacheKeepalive.handle_tick(
        data.prompt_cache_keepalive,
        token,
        keepalive_eligible?(data)
      )

    noreply(%{data | prompt_cache_keepalive: keepalive})
  end

  def handle_info({:prompt_cache_keepalive_result, token, outcome}, data) do
    keepalive =
      PromptCacheKeepalive.handle_result(
        data.prompt_cache_keepalive,
        token,
        outcome,
        keepalive_eligible?(data)
      )

    noreply(%{data | prompt_cache_keepalive: keepalive})
  end

  def handle_info({:dependency_job_result, token, result}, data) do
    handle_dependency_event(data, token, :result, result)
  end

  def handle_info({:dependency_job_timeout, token}, data) do
    handle_dependency_event(data, token, :timeout, nil)
  end

  def handle_info({:dependency_job_down, token, reason}, data) do
    handle_dependency_event(data, token, :down, reason)
  end

  def handle_info({ref, result}, data) when SystemsRuntime.Proc.is_ref(ref) and is_map(result) do
    SystemsRuntime.Proc.demonitor(ref, [:flush])

    case legacy_tool_owner(data, ref, :result) do
      nil ->
        noreply(data)

      pending ->
        noreply(begin_async_tool_terminal(data, ref, pending, result))
    end
  end

  # Model calls and summaries run as dependency jobs, which report through
  # their own messages; a monitor here belongs to a background tool.
  def handle_info({:DOWN, ref, :process, _pid, reason}, data)
      when SystemsRuntime.Proc.is_ref(ref),
      do: handle_async_tool_down(ref, reason, data)

  def handle_info(_message, data), do: noreply(data)

  @impl true
  def format_status(status) do
    Map.update(status, :state, nil, fn
      %__MODULE__{} = state ->
        %{
          state
          | revision: redact_revision(state.revision),
            session_checkpoint: if(is_nil(state.session_checkpoint), do: nil, else: :redacted),
            pending_llm: if(is_nil(state.pending_llm), do: nil, else: :redacted),
            control_prefetch: if(is_nil(state.control_prefetch), do: nil, else: :redacted)
        }

      other ->
        other
    end)
  end

  defp redact_revision(nil), do: nil

  defp redact_revision(%Revision{revision: rev, pending: pending}) do
    %{revision: rev, pending: not is_nil(pending), state: :redacted, cursor: :redacted}
  end

  defp redact_revision(_other), do: :redacted

  @impl true
  def terminate(_reason, data) do
    release_direct_screen(data)
    SalixAgent.SessionResidency.unregister(SystemsRuntime.Proc.self())
    SalixAgent.RoundConfigCache.stop(data.round_config_cache)
    _ = PromptCacheKeepalive.cancel(data.prompt_cache_keepalive)

    if is_integer(data.standing_memory_settled_seq) and data.standing_memory_settled_seq > 0 do
      _ =
        SalixAgent.StandingMemory.Scheduler.flush(
          data.agent_id,
          data.session_id,
          settled_through_seq: data.standing_memory_settled_seq
        )
    end

    :ok
  end

  # The pure kernel admits the exact live owner. Payload validation and job
  # cleanup stay at this actor boundary; no second token registry is created.
  defp handle_dependency_event(data, token, event, result) do
    case dependency_owner(data, token, event, result) do
      {:llm, pending} ->
        received_at = SalixAgent.PhaseTelemetry.now_ms()
        :ok = finish_dependency_job(pending.dependency_job, event)
        data = %{data | pending_llm: nil}

        case event do
          :result ->
            {response, duration_ms, meter_meta} = result
            meter_meta = Map.put(meter_meta, :actor_received_at_ms, received_at)
            noreply(complete_llm_response(data, pending, response, duration_ms, meter_meta))

          failure ->
            noreply(fail_pending_llm(data, pending, dependency_failure(:llm, failure, result)))
        end

      {:tool, pending} ->
        :ok = finish_dependency_job(pending.dependency_job, event)

        result =
          case event do
            :result ->
              result

            failure ->
              status = if failure == :timeout, do: "timeout", else: "crashed"

              InternalAgentRuntime.tool_error_results(
                [pending.call],
                dependency_failure(:tool, failure, result),
                status
              )
              |> hd()
          end

        noreply(begin_async_tool_terminal(data, token, pending, result))

      nil ->
        noreply(data)
    end
  end

  defp dependency_owner(data, token, event, result) do
    tool = Map.get(data.pending_async_tools, token)

    cond do
      (event != :result or valid_llm_result?(result)) and
          dependency_matches?(data.pending_llm, token, event) ->
        {:llm, data.pending_llm}

      SystemsRuntime.Proc.is_ref(token) and (event != :result or is_map(result)) and
          dependency_matches?(tool, token, event) ->
        {:tool, tool}

      true ->
        nil
    end
  end

  defp valid_llm_result?({_response, duration_ms, meter_meta}),
    do: is_integer(duration_ms) and is_map(meter_meta)

  defp valid_llm_result?(_result), do: false

  defp dependency_matches?(%{dependency_job: %DependencyJob{token: expected}}, token, event),
    do: live_dependency_event?(expected, token, event)

  defp dependency_matches?(_pending, _token, _event), do: false

  defp live_dependency_event?(expected, token, event)
       when SystemsRuntime.Proc.is_ref(expected) and SystemsRuntime.Proc.is_ref(token) do
    case SalixVerifiedKernel.AgentLoop.dependency_step({:running, expected}, {token, event}) do
      {{:retained, ^expected}, command}
      when command in [:accept_result, :accept_timeout, :accept_down] ->
        true

      _ ->
        false
    end
  end

  defp live_dependency_event?(_expected, _token, _event), do: false

  defp finish_dependency_job(job, :timeout), do: DependencyJob.cancel(job, :timeout)
  defp finish_dependency_job(job, _event), do: DependencyJob.complete(job)

  defp dependency_failure(kind, :timeout, _reason), do: {:dependency_timeout, kind}
  defp dependency_failure(kind, :down, reason), do: {:dependency_crashed, kind, reason}

  # ---- processing ----

  defp handle_async_tool_down(ref, reason, data) do
    case legacy_tool_owner(data, ref, :down) do
      nil ->
        noreply(data)

      pending ->
        result =
          InternalAgentRuntime.tool_error_results([pending.call], reason, "crashed") |> hd()

        noreply(begin_async_tool_terminal(data, ref, pending, result))
    end
  end

  defp legacy_tool_owner(data, ref, event) do
    pending = Map.get(data.pending_async_tools, ref)
    owner = if pending == nil, do: :retired, else: {:running, ref}

    case SalixVerifiedKernel.AgentLoop.dependency_step(owner, {ref, event}) do
      {{:retained, ^ref}, command} when command in [:accept_result, :accept_down] -> pending
      _ -> nil
    end
  end

  # A queued wake cannot bypass an actor-owned LLM or reply backoff.
  # Background tools remain independently wakeable as before. A handover runs
  # inside a driver step, so no handover is ever pending between steps.
  defp maybe_process_session(data) do
    if is_map(data.pending_llm) or not is_nil(data.session_retry_timer) or
         not is_nil(data.admission_retry_timer) do
      data
    else
      data
      |> Map.put(:wake_pending, false)
      |> Map.put(:activation_started_ms, SalixAgent.PhaseTelemetry.now_ms())
      |> process_session()
    end
  end

  # One read per processing entry. The owner is the only writer of its
  # session, so the revision read here is the whole truth for this callback:
  # the kernel's session driver decides every step over it, and every effect
  # commits against it and hands the next revision forward. A CAS conflict (an
  # ownership transfer, a foreign write) is the one thing that re-reads.
  defp process_session(data) do
    case owned_revision(data) do
      {:ok, revision, data} ->
        span(:salix_session_activation, fn ->
          data |> driven(revision, :full) |> run({:process, process_entry(data)}) |> conclude()
        end)

      {:error, :not_found} ->
        data |> forget() |> reset_session_retry()

      {:error, reason} ->
        apply_session_recovery(
          forget(data),
          Recovery.failure(data.session_recovery, :repair_read, reason)
        )
    end
  end

  # The ordinary async-terminal continuation has just produced this exact
  # revision in the same owner callback. When no older mailbox work is queued,
  # the driver keeps that fence through the no-compaction activation instead
  # of paying for a fresh copy of the same Session at every phase; any
  # exceptional shape falls back to the full processing path over the same
  # revision. This is the concrete combined pending -> active CAS abstracted
  # by tla/salix/SessionActivation.tla.
  defp process_session(data, %Revision{} = revision) do
    span(:salix_session_activation, fn ->
      data
      |> retain(revision)
      |> driven(revision, :fast)
      |> run({:process_fast, process_entry(data)})
      |> conclude()
    end)
  end

  # What crash repair reads from this owner: the tool calls that live
  # processes still own, and the recovery checkpoint.
  defp process_entry(data) do
    %{
      "live" =>
        live_process_tool_call_ids(data.pending_async_tools, data.pending_async_tool_commits),
      "checkpoint" => data.session_recovery
    }
  end

  # ---- the kernel's session driver ----
  #
  # The kernel's session driver (`session_step`, `VerifiedKernel.Session.Drive`)
  # sequences every processing entry: recovery and crash repair, the
  # activation decision and its commits, compaction, model rounds, and the
  # answer of a model call. This owner performs each effect the driver names
  # and answers with its result. The driver context carries the owner state,
  # the working revision, and what the effects of the entry resolved so far.
  # A driver that waits for a model call or a summary is kept with that
  # dependency and continues when it answers.

  defp driven(data, revision, entry, fields \\ %{}) do
    Map.merge(
      %{
        data: data,
        rev: revision,
        entry: entry,
        # The round configuration and the activation that a prepared round
        # starts from.
        config: nil,
        prepared: nil,
        # An overlapped activation: its running fence, the persistence gate
        # of its model call, and what the fence commits.
        fence: nil,
        gate: nil,
        prerequisite: nil,
        events: [],
        kind: nil,
        # The prepared round, and the loop host of the running round.
        prep: nil,
        host: nil,
        # A model call's answer, or its failure.
        llm: nil,
        lost: nil,
        # A direct round's options and result.
        ropts: [],
        result: nil,
        # Single-activation handover shadow telemetry deduplication state.
        handover_shadow_logged?: false,
        handover_eval_snapshot: nil,
        pending_handover_eval: nil,
        # The caller's runtime context (a direct round or an explicit
        # compaction), and a compaction's options, host, and continuation.
        ccontext: nil,
        copts: [],
        chost: nil,
        continuation: nil
      },
      fields
    )
  end

  # One driver step: `{terminal_effect, ctx, driver}` once the step ends.
  defp run(ctx, event), do: run(ctx, nil, event)

  defp run(ctx, driver, event) do
    {ctx, state} = working_state(ctx)
    {driver, effect} = traced_step(ctx, state, driver, event)
    perform(ctx, state, driver, effect)
  end

  # The step after recovery runs crash repair; the step after a round's
  # preparation builds its request.
  defp traced_step(ctx, state, %{"phase" => "recover"} = driver, event),
    do: span(:salix_session_repair, fn -> step(ctx, state, driver, event) end)

  defp traced_step(ctx, state, %{"phase" => "round_prepare"} = driver, event),
    do: span(:salix_round_conversation, fn -> step(ctx, state, driver, event) end)

  defp traced_step(ctx, state, driver, event), do: step(ctx, state, driver, event)

  defp step(ctx, state, driver, event),
    do: SessionDriver.step(state, driver, event, reader(ctx, state))

  defp span(name, fun) do
    SystemsObservability.Trace.with_span(
      name,
      %{component: "salix_agent", surface: SystemsObservability.Context.current_surface()},
      fun
    )
  end

  defp answer(ctx, driver, value), do: run(ctx, driver, {:done, value})

  # A path that forgot the revision reads the session again before the next
  # step; a session that does not exist is born by its first commit.
  defp working_state(%{rev: %Revision{state: state}} = ctx), do: {ctx, state}

  defp working_state(%{data: data} = ctx) do
    case InternalSessionStore.read_revision(data.agent_id, data.session_id) do
      {:ok, revision} -> {%{ctx | rev: revision}, revision.state}
      {:error, _} -> {ctx, InternalSession.new(data.agent_id, data.session_id)}
    end
  end

  # The driver reads crash repair facts and, while a round builds its
  # request, stored images and results.
  defp reader(%{prep: prep}, state) do
    repair = Repair.reader(state)

    fn
      {:request_image, _} = request when is_map(prep) -> Round.request_reader(prep).(request)
      {:request_result, _} = request when is_map(prep) -> Round.request_reader(prep).(request)
      request -> repair.(request)
    end
  end

  # The driver ends a step with an idle machine, or waits for a dependency.
  defp perform(ctx, _state, %{"phase" => "idle"} = driver, effect), do: {effect, ctx, driver}
  defp perform(ctx, _state, driver, :await), do: {:await, ctx, driver}
  defp perform(ctx, state, driver, effect), do: effect(ctx, state, driver, effect)

  # ---- driver effects ----

  defp effect(ctx, _state, driver, :recover) do
    %{agent_id: agent_id, session_id: session_id, session_recovery: checkpoint} = ctx.data

    {result, revision, _checkpoint} =
      InternalSession.Command.run(agent_id, session_id, ctx.rev, :recover, nil, checkpoint)

    answer(%{ctx | rev: revision}, driver, result)
  end

  defp effect(ctx, _state, driver, {:apply_recovery, recovery}),
    do: answer(apply_recovery(ctx, recovery), driver, :ok)

  # Crash repair events arm the timers they carry.
  defp effect(ctx, _state, driver, {:commit, events, _opts, %{"timers" => true}}) do
    %{agent_id: agent_id, session_id: session_id} = ctx.data

    case commit_revision_events(agent_id, session_id, ctx.rev, events) do
      {:ok, committed} -> answer(%{ctx | rev: committed}, driver, :ok)
      {:error, _} = error -> answer(ctx, driver, error)
    end
  end

  defp effect(%{host: host} = ctx, state, driver, {:commit, _, _, _} = effect)
       when is_map(host),
       do: round_effect(ctx, state, driver, effect)

  defp effect(%{chost: chost} = ctx, _state, driver, {:commit, _, _, _} = effect)
       when is_map(chost),
       do: handover_effect(ctx, driver, effect)

  # A model call that never started records its failure over the session as
  # stored now: the round that failed may have restored its status already.
  defp effect(ctx, _state, driver, {:commit, events, opts, %{"fresh" => true} = mode}),
    do: commit(%{ctx | rev: nil}, driver, {events, opts, mode})

  defp effect(ctx, _state, driver, {:commit, events, opts, mode}),
    do: commit(ctx, driver, {events, opts, mode})

  # No unfenced state leaves a processing entry.
  defp effect(%{rev: %Revision{pending: nil}} = ctx, _state, driver, :fence),
    do: answer(ctx, driver, :ok)

  defp effect(ctx, _state, driver, :fence) do
    %{agent_id: agent_id, session_id: session_id} = ctx.data

    case InternalSessionStore.durable_fence(agent_id, session_id, ctx.rev) do
      {:ok, committed} -> answer(%{ctx | rev: committed}, driver, :ok)
      error -> answer(ctx, driver, error)
    end
  end

  # Activation projects the queued input onto the working revision; the
  # driver decides on the projection.
  defp effect(ctx, _state, driver, {:plan, mode}) do
    {planned, outcome, changed} = InternalSessionStore.plan_revision(ctx.rev, mode)
    answer(%{ctx | rev: planned}, driver, {outcome, changed})
  end

  # The combined activation CAS: the materialization, the visible-reply
  # installation, the prompt snapshot, and the active status.
  # After an async result, only the overlapped activation carries the
  # result's prerequisite; any other activation commits the result alone.
  defp effect(%{entry: :prefetch} = ctx, _state, driver, {:command, :activate, _args}),
    do: answer(ctx, driver, {:error, :sequential_activation})

  defp effect(ctx, _state, driver, {:command, :activate, args}) do
    case run_session_activation(ctx.data, ctx.rev, args) do
      {:ok, data, committed} ->
        ctx = %{ctx | data: data, rev: committed, prepared: prepared_activation(ctx, committed)}
        answer(ctx, driver, :ok)

      {:error, reason, data} ->
        answer(%{ctx | data: forget(data)}, driver, {:error, reason})
    end
  end

  defp effect(ctx, _state, driver, :round_config) do
    case resolve_round_config(ctx.data, ctx.rev.state, nil) do
      {:ok, config, data} ->
        case write_miniskills(%{ctx | data: data, config: config}, config) do
          {:ok, ctx} ->
            {facts_map, ctx} = config_facts(ctx, config)
            answer(ctx, driver, {:ok, facts_map})

          {:error, reason, _ctx} ->
            answer(ctx, driver, {:error, reason})
        end

      {:error, reason, data} ->
        answer(%{ctx | data: data}, driver, {:error, reason})
    end
  end

  defp effect(ctx, _state, driver, {:speculate, args}), do: speculate(ctx, driver, args)
  defp effect(ctx, _state, driver, :await_fence), do: await_fence(ctx, driver)

  # A round after a lost commit race reads the winner's durable view; it
  # never reuses the losing projection.
  defp effect(ctx, _state, driver, :refresh) do
    %{agent_id: agent_id, session_id: session_id} = ctx.data

    case InternalSessionStore.read_revision(agent_id, session_id) do
      {:ok, revision} ->
        answer(%{ctx | rev: revision, data: retain(ctx.data, revision)}, driver, :ok)

      {:error, reason} ->
        answer(%{ctx | data: forget(ctx.data)}, driver, {:error, unstarted(reason)})
    end
  end

  defp effect(ctx, _state, driver, {:set_timer, :retry, retry_at}),
    do: answer(%{ctx | data: schedule_llm_retry(ctx.data, retry_at)}, driver, :ok)

  defp effect(ctx, _state, driver, {:cancel_timer, :retry}),
    do: answer(%{ctx | data: cancel_llm_retry_timer(ctx.data)}, driver, :ok)

  defp effect(ctx, _state, driver, {:fact, {:delegates_busy, wait}}) do
    %{agent_id: agent_id, session_id: session_id} = ctx.data
    answer(ctx, driver, SalixAgent.WaitExtension.busy?(agent_id, session_id, wait))
  end

  defp effect(%{host: nil, llm: nil} = ctx, _state, driver, {:fact, :canonical_router}),
    do: answer(ctx, driver, canonical_router_session?(ctx.data))

  defp effect(%{host: nil} = ctx, state, driver, {:fact, :canonical_router}),
    do: answer(ctx, driver, SalixAgent.TerminalReply.canonical_router?(state))

  defp effect(%{host: nil} = ctx, _state, driver, {:notify, :wait_extended, {wait, path}}) do
    log_wait_extended(ctx.data.agent_id, ctx.data.session_id, wait, path)
    answer(ctx, driver, :ok)
  end

  defp effect(ctx, _state, driver, {:round_prepare, kind}), do: round_prepare(ctx, driver, kind)

  defp effect(ctx, _state, driver, {:round_abandon, reason}) do
    _ = Round.abandon(ctx.prep, reason)
    answer(%{ctx | prep: nil}, driver, :ok)
  end

  defp effect(ctx, _state, driver, {:call_model, request, facts}),
    do: call_model(ctx, driver, request, facts)

  defp effect(%{llm: %{} = llm, host: nil} = ctx, _state, driver, {:round, _facts}) do
    case Round.response_host(
           round_context(ctx),
           llm.pending,
           llm.response,
           llm.duration_ms,
           llm.meter_meta
         ) do
      {:ok, host} -> answer(%{ctx | host: host}, driver, :ok)
      {:error, _} = error -> answer(ctx, driver, error)
    end
  end

  defp effect(ctx, _state, driver, {:round_outcome, outcome}),
    do: round_outcome(ctx, driver, outcome)

  defp effect(%{lost: %{}} = ctx, _state, driver, {:call_failed, committed}),
    do: round_lost(ctx, driver, committed)

  # A model call that never started.
  defp effect(ctx, _state, driver, {:call_failed, committed}) do
    if committed, do: notify_session_updated(ctx.data)
    :ok = SalixAgent.ActivityEvent.idle(ctx.data.agent_id, ctx.data.session_id)
    answer(ctx, driver, :ok)
  end

  defp effect(ctx, _state, driver, effect)
       when elem(effect, 0) in [:compacted, :compaction_facts],
       do: handover_effect(ctx, driver, effect)

  # The effects of a round's loop: its record, tools, results, notices, and
  # commits.
  defp effect(ctx, state, driver, effect), do: round_effect(ctx, state, driver, effect)

  # A commit that meets a newer session asks the driver to rebuild the step
  # against it; a rebuilt step that took another branch continues from there.
  defp commit(ctx, driver, step) do
    %{agent_id: agent_id, session_id: session_id} = ctx.data

    case SessionDriver.commit(agent_id, session_id, ctx.rev, driver, step) do
      {:ok, revision, next} ->
        count_round_cut(agent_id, driver, ctx.rev, revision, step)
        answer(%{ctx | rev: revision}, next, :ok)

      {:rerouted, revision, driver, effect} ->
        perform(%{ctx | rev: revision}, revision.state, driver, effect)

      {:error, reason} = error ->
        Logger.warning(
          "internal session #{agent_id}/#{session_id} commit failed: #{inspect(reason)}"
        )

        answer(ctx, driver, error)
    end
  end

  # `salix.sessions.round_cut.total` (`Salix.Telemetry`): crash repair took a
  # Session stored `active` back to idle, so the round that its previous owner
  # ran was cut. A live round never reaches crash repair: its owner holds it.
  defp count_round_cut(
         agent_id,
         %{"phase" => "repair_commit"},
         %Revision{state: before},
         %Revision{state: after_repair},
         {events, _opts, _mode}
       ) do
    if InternalSession.status(before) == :active and
         InternalSession.status(after_repair) != :active do
      SystemsRuntime.Telemetry.execute([:salix, :session, :round_cut], %{count: 1}, %{
        kind: agent_role(agent_id),
        phase: round_cut_phase(events)
      })
    end

    :ok
  end

  defp count_round_cut(_agent_id, _driver, _before, _after, _step), do: :ok

  # A label only: a failed read never changes the repair.
  defp agent_role(agent_id) do
    case SalixAgent.Control.get(agent_id) do
      {:ok, %{"role" => role}} when role in ["router", "worker"] -> role
      _ -> "other"
    end
  catch
    _kind, _reason -> "other"
  end

  # What the round had in flight, from the notices crash repair queued for
  # the model (`VerifiedKernel.Session.Restart`).
  defp round_cut_phase(events) do
    payloads =
      for %{"type" => "queue_append", "payload" => %{"type" => "runtime_recovered"} = p} <-
            events,
          do: p

    cond do
      Enum.any?(payloads, &Map.has_key?(&1, "failed_llm_call")) ->
        "llm_call"

      Enum.any?(payloads, fn p ->
        p["failed_tool_calls"] not in [nil, []] or
            p["pending_external_callback_tool_calls"] not in [nil, []]
      end) ->
        "tool_call"

      true ->
        "other"
    end
  end

  defp round_effect(ctx, state, driver, effect) do
    host = %{ctx.host | context: Map.put(ctx.host.context, :revision, ctx.rev)}

    case Round.effect(host, state, driver, effect) do
      {:answer, value, host, driver} ->
        answer(with_host(ctx, host), driver, value)

      {:rerouted, host, state, driver, effect} ->
        perform(with_host(ctx, host), state, driver, effect)
    end
  end

  defp with_host(ctx, host), do: %{ctx | host: host, rev: host.context[:revision] || ctx.rev}

  defp round_context(ctx),
    do: Map.put(ctx.ccontext || runtime_context(ctx.data), :revision, ctx.rev)

  # The activation's prompt and the cache facts of its handover check: the
  # Session's own choice and size, the model configuration, and the newest
  # confirmed keepalive touch.
  defp config_facts(ctx, config) do
    touch =
      case keepalive_touch(ctx.data) do
        {at_ms, generation} ->
          %{"cache_touch_ms" => at_ms, "cache_touch_generation" => generation}

        nil ->
          %{}
      end

    already_captured? =
      ctx.handover_shadow_logged? or not is_nil(ctx.pending_handover_eval)

    {compaction, snapshot, pending_eval} =
      Handover.eval_for_activation(ctx.rev.state, config.llm_opts, touch, %{
        agent_id: ctx.data.agent_id,
        session_id: ctx.data.session_id,
        already_logged?: already_captured?,
        system_prompt: config.session_config.system_prompt
      })

    ctx = %{
      ctx
      | handover_eval_snapshot: ctx.handover_eval_snapshot || snapshot,
        pending_handover_eval: ctx.pending_handover_eval || pending_eval
    }

    {%{
       "prompt" => config.session_config.system_prompt,
       "compaction" => compaction
     }, ctx}
  end

  defp prepared_activation(%{config: nil}, _revision), do: nil

  defp prepared_activation(%{config: config}, revision) do
    %{
      session: revision.state,
      revision: revision,
      session_config: config.session_config,
      llm_opts: config.llm_opts
    }
  end

  defp unstarted(reason), do: {:unstarted, llm_failure_detail(reason)}

  defp llm_failure_detail(reason), do: inspect(reason, limit: 20, printable_limit: 2048)

  # A direct round (an operator or test entry) runs on the same driver as the
  # owner's own rounds. Its caller gets the round's result, and a failure is
  # the caller's to handle, so it applies no recovery.
  defp direct_round(data, revision, context, opts) do
    context = Map.put_new(context, :session_actor_pid, SystemsRuntime.Proc.self())
    ctx = driven(data, revision, :direct, %{ccontext: context, ropts: opts})

    case run(ctx, {:round_run, :normal}) do
      {:await, _ctx, _driver} = step ->
        data = conclude(step)
        context = Map.put(context, :revision, data.revision)
        {{:ok, context, {:llm_pending, data.pending_llm}}, data}

      {{failure, reason}, ctx, _driver} when failure in [:round_failure, :activation_error] ->
        {{:error, reason}, forget(ctx.data)}

      {{:recovery_failure, _stage, reason}, ctx, _driver} ->
        {{:error, reason}, forget(ctx.data)}

      {_end, ctx, _driver} = step ->
        {ctx.result || {:error, :round_not_run}, conclude(step)}
    end
  end

  # ---- recovery ----

  defp apply_recovery(ctx, recovery) do
    recovery = struct!(Recovery, recovery) |> Map.put(:session, ctx.rev && ctx.rev.state)

    data =
      case recovery.action do
        action when action in [:continue, :settled] ->
          ctx.data |> retain(ctx.rev) |> retire_repaired_async_tool_owners(ctx.rev)

        _failed ->
          Logger.warning(
            "internal session #{ctx.data.agent_id}/#{ctx.data.session_id} repair failed: #{inspect(recovery.reason)}"
          )

          ctx.data
      end

    %{ctx | data: apply_session_recovery(data, recovery)}
  end

  # ---- the overlapped activation ----
  #
  # The activation CAS and the first provider request run in parallel: the
  # activation is prepared up to its durable fence, the fence runs in a task,
  # and the round starts the provider dependency behind a persistence gate
  # that opens only once the fence has landed. The owner stays in this
  # callback until then, so no other mailbox entry writes through the
  # in-flight CAS. A failed fence cancels the speculative request; the
  # ordinary recovery path re-reads and re-activates.
  #
  # A blocked session (a provider call, compaction or retry timer pending)
  # never speculates: the retry fence decides when the next round may start.
  defp speculate(ctx, driver, args) do
    data = ctx.data

    with false <- process_blocked?(data),
         {{:awaiting_fence, continuation}, prepared, _checkpoint} <-
           InternalSession.Command.prepare(
             data.agent_id,
             data.session_id,
             ctx.rev,
             :activate,
             args,
             data.session_checkpoint
           ),
         {:ok, task} <-
           InternalSessionStore.start_command_fence(
             data.agent_id,
             data.session_id,
             continuation,
             ctx.prerequisite
           ) do
      ctx = %{ctx | fence: task, gate: SystemsRuntime.Proc.make_ref(), rev: prepared}
      answer(%{ctx | prepared: prepared_activation(ctx, prepared)}, driver, :started)
    else
      _not_speculating -> answer(ctx, driver, :sequential)
    end
  end

  # The fence is always joined, even when the round did not start.
  defp await_fence(ctx, driver) do
    data = ctx.data

    with {:ok, confirmed} <- InternalSessionStore.await_durable_fence(ctx.fence),
         {:ok, committed, checkpoint} <-
           InternalSession.Command.resume_fence(data.agent_id, data.session_id, confirmed) do
      data = %{data | session_checkpoint: checkpoint} |> retain(committed) |> fence_landed(ctx)
      ctx = %{ctx | data: open_gate(data), rev: committed, fence: nil}
      answer(%{ctx | prepared: prepared_activation(ctx, committed)}, driver, :ok)
    else
      {:error, reason} ->
        failed(ctx, driver, reason)

      {{:error, reason}, _revision, _checkpoint} ->
        failed(ctx, driver, reason)
    end
  end

  # An inbound activation settles the retry state when its fence lands. After
  # an async result, the result commit that follows settles it and notifies.
  defp fence_landed(data, %{entry: :prefetch}), do: data

  defp fence_landed(data, _ctx) do
    data = reset_session_retry(data)
    notify_session_updated(data)
    data
  end

  # A failed fence cancels the speculative request of an inbound activation.
  # After an async result, the gated request stays pending: it blocks another
  # dispatch while the result commit retries, and that commit releases it.
  defp failed(%{entry: :prefetch} = ctx, driver, reason),
    do: answer(%{ctx | fence: nil}, driver, {:error, reason})

  defp failed(ctx, driver, reason) do
    data = ctx.data |> release_failed_prefetch() |> forget()
    answer(%{ctx | data: data, fence: nil}, driver, {:error, reason})
  end

  # The activation landed: a model call that started beside it may publish.
  defp open_gate(%{pending_llm: %{persistence_gate: gate} = llm} = data) do
    :ok =
      SalixAgent.ActivityEvent.thinking(
        data.agent_id,
        data.session_id,
        nil,
        llm[:visible_reply_scope]
      )

    SystemsRuntime.Proc.send(llm.pid, {:persistence_fence, gate, true})
    %{data | pending_llm: Map.delete(llm, :persistence_gate)}
  end

  defp open_gate(data), do: data

  # ---- rounds ----

  # A round that the driver prepares is not the answered model call: its
  # failure recovers as a round failure.
  defp round_prepare(ctx, driver, :failure) do
    {config, host} = Round.failure_config(round_context(ctx), ctx.data.session_id)
    answer(%{ctx | host: host, kind: :failure, llm: nil}, driver, {:ok, config})
  end

  defp round_prepare(ctx, driver, kind) do
    case round_config(%{ctx | llm: nil}, kind) do
      {:ok, ctx} ->
        data = ctx.data
        started = data.activation_started_ms
        # The stamp belongs to exactly one dispatch; a later round on this
        # actor gets its own from its own processing entry.
        ctx = %{ctx | data: %{data | activation_started_ms: nil}, kind: kind}
        {context, opts} = round_opts(ctx, kind)
        opts = maybe_put_activation_started(opts, started)

        # The request is built over the session that the preparation
        # committed: its active status and prompt snapshot.
        case Round.prepare(context, data.session_id, opts) do
          {:guard, config, host} ->
            answer(
              %{ctx | host: host, rev: host.context[:revision] || ctx.rev},
              driver,
              {:ok, config}
            )

          {:request, config, prep} ->
            answer(
              %{ctx | prep: prep, rev: prep.context[:revision] || ctx.rev},
              driver,
              {:ok, config}
            )

          {:error, _} = error ->
            answer(ctx, driver, error)
        end

      {:error, reason, ctx} ->
        ctx = %{ctx | data: forget(ctx.data), result: {:error, reason}}
        answer(ctx, driver, {:error, unstarted(reason)})
    end
  end

  # A round on an activation uses the configuration its activation resolved;
  # any other round resolves its own.
  defp round_config(%{config: %{}, prepared: %{}} = ctx, kind)
       when kind in [:guard, :prepared, :speculative],
       do: {:ok, ctx}

  defp round_config(ctx, _kind) do
    case resolve_round_config(ctx.data, ctx.rev.state, nil) do
      {:ok, config, data} ->
        write_miniskills(%{ctx | data: data, config: config, prepared: nil}, config)

      {:error, reason, data} ->
        {:error, reason, %{ctx | data: data}}
    end
  end

  defp round_opts(ctx, :speculative) do
    context = Map.put(round_context(ctx), :persistence_gate, ctx.gate)

    opts =
      [resolved_round_config: ctx.config, prepared_activation: ctx.prepared, speculative: true]
      |> maybe_put_thinking_replay_after(ctx.data, ctx.rev)

    {context, opts}
  end

  defp round_opts(ctx, kind) do
    opts =
      [resolved_round_config: ctx.config, runtime_failure_reply: kind == :guard]
      |> maybe_put_prepared_activation(ctx.prepared)
      |> maybe_put_thinking_replay_after(ctx.data, ctx.rev)

    {round_context(ctx), Keyword.merge(ctx.ropts, opts)}
  end

  defp maybe_put_thinking_replay_after(opts, data, rev) do
    boundary = data.thinking_replay_after
    session = rev && rev.state

    next_id =
      if InternalSession.is_session(session),
        do: InternalSession.get(session, :next_message_id),
        else: nil

    ack_id =
      if InternalSession.is_session(session),
        do: InternalSession.get(session, :last_ack_message_id),
        else: nil

    cond do
      not (is_integer(boundary) and boundary > 0) -> opts
      is_integer(next_id) and next_id <= boundary -> opts
      is_integer(ack_id) and ack_id >= boundary -> opts
      true -> Keyword.put(opts, :thinking_replay_after, boundary)
    end
  end

  defp remember_thinking_replay_after(data, boundary)
       when is_integer(boundary) and boundary > 0 do
    %{data | thinking_replay_after: max(data.thinking_replay_after || 0, boundary)}
  end

  defp remember_thinking_replay_after(data, _boundary), do: data

  defp call_model(ctx, driver, request, facts) do
    data = cancel_prompt_cache_keepalive(ctx.data)
    ctx = %{ctx | data: data}

    case Round.start(ctx.prep, request, facts) do
      # The speculative call waits for its activation's fence.
      {:ok, _context, {:llm_pending, pending}} when ctx.kind == :speculative ->
        pending = Map.put(pending, :persistence_gate, ctx.gate)
        data = cancel_admission_retry(data)
        data = %{data | pending_llm: pending, admission_refusals: 0}
        answer(%{ctx | data: data, prep: nil}, driver, :started)

      {:ok, context, {:llm_pending, pending}} ->
        data = data |> retain(context) |> reset_session_retry() |> cancel_admission_retry()
        notify_session_updated(data)

        data =
          %{data | pending_llm: pending, admission_refusals: 0}
          |> stop_cancelled_pending_async_tools(context)

        answer(%{ctx | data: data, prep: nil, rev: context.revision}, driver, :started)

      {:error, {:dependency_saturated, :llm} = reason} ->
        Logger.warning(
          "internal session #{data.agent_id}/#{data.session_id} llm admission failed: #{inspect(reason)}"
        )

        answer(
          %{ctx | data: refused_admission(data, ctx.kind), prep: nil, result: {:error, reason}},
          driver,
          {:error, unstarted(reason)}
        )

      {:error, {:billing_unavailable, decision}} ->
        error =
          {:error, SalixAgent.BillingAvailability.error(decision, guest?: guest_round?(ctx))}

        answer(%{ctx | prep: nil, result: error}, driver, error)

      {:error, _} = error ->
        answer(%{ctx | prep: nil}, driver, error)
    end
  end

  defp guest_round?(%{config: %{runtime_config: %{purpose: purpose}}}),
    do: SalixAgent.GuestPolicy.guest_purpose?(purpose)

  defp guest_round?(%{
         data: %{round_config_cache: %{current: %{runtime_config: %{purpose: purpose}}}}
       }),
       do: SalixAgent.GuestPolicy.guest_purpose?(purpose)

  defp guest_round?(_ctx), do: false

  # A round's outcome, before the driver decides what follows it.
  defp round_outcome(ctx, driver, outcome) do
    result =
      if SalixAgent.BillingAvailability.denied?(ctx.result),
        do: ctx.result,
        else: Round.round_result(ctx.host, outcome)

    data =
      if SalixAgent.BillingAvailability.denied?(result),
        do: ctx.data |> reset_session_retry() |> reply_direct_round_waiter(result),
        else: ctx.data

    ctx = %{ctx | data: data, host: nil, result: result}

    case result do
      {:ok, context, outcome} ->
        data =
          ctx.data
          |> retain(context)
          |> reset_session_retry()
          |> maybe_arm_prompt_cache_keepalive(ctx.llm, outcome)
          |> maybe_schedule_standing_memory(ctx.llm, outcome)
          |> settle_round(context, outcome)

        answer(
          %{
            ctx
            | data: data,
              rev: context.revision
          },
          driver,
          :ok
        )

      {:error, _reason} ->
        answer(%{ctx | data: cancel_prompt_cache_keepalive(ctx.data)}, driver, :ok)
    end
  end

  defp settle_round(data, context, {:async_tools_started, pending} = outcome) do
    pending_async_tools =
      Enum.reduce(pending, data.pending_async_tools, fn item, acc ->
        Map.put(acc, item.ref, item)
      end)

    notify_session_updated(data)

    %{data | pending_async_tools: pending_async_tools}
    |> stop_cancelled_pending_async_tools(context)
    |> reply_direct_round_waiter({:ok, context, outcome})
  end

  # A handover follows an overflow. A candidate that cannot reserve a
  # disposition must not immediately redispatch; send refusals already
  # reserve and settle their source.
  defp settle_round(data, _context, outcome)
       when outcome in [:context_overflow, :guard_failure_parked],
       do: data

  defp settle_round(data, context, outcome) do
    notify_session_updated(data)
    _ = SalixAgent.Titles.maybe_generate_async(context, data.session_id)
    _ = TrajectoryEval.Runner.maybe_eval_async(context, data.session_id, outcome)

    data
    |> stop_cancelled_pending_async_tools(context)
    |> reply_direct_round_waiter({:ok, context, outcome})
  end

  # The events of a lost model call have landed, or could not.
  defp round_lost(%{lost: %{pending: pending, reason: reason} = lost} = ctx, driver, committed) do
    data = ctx.data

    if committed do
      SalixAgent.RunTelemetry.emit_agent_run(
        (pending[:meter_ctx] || %{})
        |> Map.merge(%{
          agent_id: data.agent_id,
          salix_agent_id: data.agent_id,
          session_id: pending.session_id,
          session: ctx.rev.state,
          trace_ctx: pending[:trace_ctx],
          status: "actor_failed"
        })
      )

      _ =
        Round.report_lost_call(
          round_context(ctx),
          pending,
          lost_call_detail(reason, lost[:progress])
        )
    end

    activity_scope = pending[:visible_reply_scope]
    SalixAgent.ActivityEvent.llm_failed(data.agent_id, pending.session_id, activity_scope)
    SalixAgent.ActivityEvent.idle(data.agent_id, pending.session_id, activity_scope)
    notify_session_updated(data)

    _ =
      TrajectoryEval.Runner.maybe_eval_async(
        %{agent_id: data.agent_id, session_id: pending.session_id},
        pending.session_id,
        {:error, reason}
      )

    answer(%{ctx | data: reply_direct_round_waiter(data, {:error, reason})}, driver, :ok)
  end

  # What a Worker's Task is told about a lost call that the request time limit
  # ended: whether the model sent nothing, or was still producing output (an
  # answer or reasoning longer than the limit allows). The killed attempt's
  # stream progress tells them apart. Any other cause is the runtime's own.
  defp lost_call_detail({:dependency_timeout, _kind}, progress) do
    if producing_output?(progress),
      do: %{
        "message" =>
          "the model was still producing output (its answer or reasoning) " <>
            "when the time limit for one request ended it"
      },
      else: %{"message" => "the model did not answer in time"}
  end

  defp lost_call_detail(_reason, _progress), do: nil

  defp producing_output?(%{in_flight: true, content_deltas: deltas}),
    do: is_integer(deltas) and deltas > 0

  defp producing_output?(_progress), do: false

  # ---- model calls ----

  # A speculative request whose activation fence never landed is not the
  # session's model call: its gate stayed closed, so nothing it produced was
  # published. Its answer or failure is dropped, and processing continues.
  defp complete_llm_response(data, %{persistence_gate: _} = pending, _response, _ms, _meta),
    do: drop_unfenced_llm(data, pending)

  defp complete_llm_response(data, pending, response, duration_ms, meter_meta) do
    data = remember_thinking_replay_after(data, meter_meta[:thinking_replay_after])

    SalixStore.ReadScope.run(fn ->
      {revision, data} = resident_revision(data)

      llm = %{
        pending: pending,
        response: response,
        duration_ms: duration_ms,
        meter_meta: meter_meta
      }

      data
      |> driven(revision, :response, %{
        llm: llm,
        handover_shadow_logged?: Map.get(pending, :handover_shadow_logged?, false)
      })
      |> run(pending.driver, {:model, guard_response(revision, pending, response)})
      |> conclude()
    end)
  end

  # The kernel settles a standalone `end_turn` as soon as it reads the
  # response, so premature sends before a queued same-thread follow-up and a
  # done that drops an automatic proactive handoff without recording
  # `proactive.act` are refused here (`SalixAgent.FollowupReplyGuard`,
  # `SalixAgent.ProactiveHandoffGuard`). A done that leaves a person of the
  # activation without an outcome is refused by the kernel's source ledger.
  defp guard_response(%Revision{state: state}, pending, response) do
    phase = pending[:visible_reply_phase] || :clean

    response
    |> SalixAgent.FollowupReplyGuard.guard(state, pending[:role], phase)
    |> SalixAgent.ProactiveHandoffGuard.guard(state, pending[:role], phase)
  end

  defp guard_response(_revision, _pending, response), do: response

  # A failed provider call ends the current activation. The driver records the
  # failure at the round's transcript position and processes again only when
  # input arrived during the call, so the same transcript is not requested
  # again at once.
  defp fail_pending_llm(data, %{persistence_gate: _} = pending, _reason),
    do: drop_unfenced_llm(data, pending)

  defp fail_pending_llm(data, pending, reason) do
    # The job is already dead; the progress array it wrote to is not.
    progress = SalixAgent.StreamProgress.snapshot(pending[:stream_progress])

    Logger.warning(
      "internal session #{data.agent_id}/#{pending.session_id} llm task failed: #{inspect(reason)}" <>
        stream_progress_summary(progress),
      stream_progress: progress
    )

    record_killed_attempt(pending, reason, progress)

    case pending[:visible_reply_scope] do
      %{} = scope -> VisibleReply.cancel(data.agent_id, pending.session_id, scope)
      _ -> :ok
    end

    {revision, data} = resident_revision(data)

    facts = %{
      "detail" => llm_failure_detail(reason),
      "queue_snapshot" => pending[:next_queue_id_snapshot]
    }

    data
    |> driven(revision, :lost, %{lost: %{pending: pending, reason: reason, progress: progress}})
    |> run(pending.driver, {:model_lost, facts})
    |> conclude()
  end

  # A dependency failure can end an attempt the retry loop never saw return,
  # so the loop's per-attempt fact is written here instead, with what the
  # stream had received (see `SalixAgent.AttemptTelemetry`). An attempt that
  # already returned has its fact from the loop: the job died after it (a
  # retry backoff, an exhausted request re-raising, work after a completed
  # call), and writing it again would replace that row under the same key.
  defp record_killed_attempt(_pending, _reason, %{in_flight: false}), do: :ok

  defp record_killed_attempt(pending, reason, progress)
       when is_tuple(reason) and tuple_size(reason) >= 2 and
              elem(reason, 0) in [:dependency_timeout, :dependency_crashed] do
    _ =
      SalixAgent.AttemptTelemetry.emit_killed(
        pending[:meter_ctx] || %{},
        SalixAgent.Round.llm_request_max_attempts(),
        reason,
        progress
      )

    :ok
  end

  defp record_killed_attempt(_pending, _reason, _progress), do: :ok

  defp stream_progress_summary(nil), do: ""

  defp stream_progress_summary(progress) do
    state = if progress.in_flight, do: "in flight", else: "returned"

    " (attempt #{progress.attempt} #{state}, #{progress.elapsed_ms} ms in: " <>
      "#{progress.received_chunks || 0} body chunks / #{progress.received_bytes || 0} bytes, " <>
      "first at #{progress.first_body_ms || "-"} ms, last at #{progress.last_body_ms || "-"} ms; " <>
      "#{progress.content_deltas} content deltas, last at #{progress.last_content_ms || "-"} ms)"
  end

  defp drop_unfenced_llm(data, pending) do
    Logger.info(
      "internal session #{data.agent_id}/#{pending.session_id} dropped a speculative model call whose activation did not land"
    )

    request_process(data)
  end

  # A session that does not exist yet is born by its first commit.
  defp resident_or_new(data) do
    case owned_revision(data) do
      {:error, :not_found} -> {:ok, nil, forget(data)}
      other -> other
    end
  end

  defp resident_revision(data) do
    case owned_revision(data) do
      {:ok, revision, data} -> {revision, data}
      {:error, _} -> {nil, forget(data)}
    end
  end

  # ---- handover ----

  defp start_handover(data, mode, context, opts, continuation) do
    opts = Keyword.put_new(opts, :cache_touch, keepalive_touch(data))
    data = cancel_prompt_cache_keepalive(data)
    event = Handover.event(mode, opts, elem(continuation, 0))

    data
    |> driven(data.revision, :compaction, %{
      ccontext: context,
      copts: opts,
      continuation: continuation
    })
    |> run(event)
    |> conclude()
  end

  # A handover check before a round, or an overflow recovery. A session that
  # was never stored hands over its new state. The round's model
  # configuration and the keepalive's confirmed touch are its facts.
  defp handover_host(%{chost: nil} = ctx, state) do
    context = Map.put(ctx.ccontext || runtime_context(ctx.data), :revision, ctx.rev)
    opts = Keyword.put_new(ctx.copts, :cache_touch, keepalive_touch(ctx.data))

    opts =
      case ctx.config do
        %{llm_opts: llm_opts, session_config: %{system_prompt: system_prompt}} ->
          opts
          |> Keyword.put_new(:llm_opts, llm_opts)
          |> Keyword.put_new(:system_prompt, system_prompt)

        %{llm_opts: llm_opts} ->
          Keyword.put_new(opts, :llm_opts, llm_opts)

        _ ->
          opts
      end

    opts =
      opts
      |> Keyword.put_new(:shadow_eval_logged?, ctx.handover_shadow_logged?)
      |> Keyword.put_new(:last_eval_snapshot, ctx.handover_eval_snapshot)
      |> Keyword.put_new(:pending_shadow_eval, ctx.pending_handover_eval)

    Handover.host(context, state, opts)
  end

  defp handover_host(%{chost: chost, rev: %Revision{} = revision}, _state) do
    %{chost | context: Map.put(chost.context, :revision, revision), state: revision.state}
  end

  defp handover_host(%{chost: chost}, _state), do: chost

  defp handover_effect(ctx, driver, effect) do
    {ctx, state} = working_state(ctx)

    case Handover.perform(handover_host(ctx, state), driver, effect) do
      {:answer, value, chost, driver} ->
        answer(with_chost(ctx, chost), driver, value)

      {:rerouted, chost, driver, effect} ->
        ctx = with_chost(ctx, chost)
        {ctx, state} = working_state(ctx)
        perform(ctx, state, driver, effect)

      {:result, result} ->
        handed_over(%{ctx | chost: nil}, driver, result)
    end
  end

  # Archiving writes the session again behind the committed revision; the
  # next step reads the archived state once.
  defp with_chost(ctx, chost) do
    logged? = ctx.handover_shadow_logged? or Map.get(chost, :shadow_eval_logged?, false)

    %{
      ctx
      | chost: chost,
        rev: chost.context[:revision],
        handover_shadow_logged?: logged?,
        pending_handover_eval: if(logged?, do: nil, else: Map.get(chost, :pending_shadow_eval)),
        handover_eval_snapshot: ctx.handover_eval_snapshot || Map.get(chost, :last_eval_snapshot)
    }
  end

  # The newest keepalive that the provider confirmed, with the generation it
  # touched: `{at_ms, generation}` or `nil`.
  defp keepalive_touch(data), do: PromptCacheKeepalive.touch(data.prompt_cache_keepalive)

  # The handover's result reaches its continuation before the driver decides
  # what follows it. A new generation ends the keepalive of the old one.
  defp handed_over(ctx, driver, result) do
    data = retain_round_result(ctx.data, result)

    data =
      case result do
        {:ok, _context, %{"status" => "handed_over"}} -> cancel_prompt_cache_keepalive(data)
        _ -> data
      end

    case {ctx.continuation, result} do
      # Explicit synchronous callers get the handover's result; only a failed
      # owner/store commit is returned as {:error, reason}.
      {{:reply, from}, _result} ->
        SystemsRuntime.Server.reply(from, result)

      {{:control, _entry}, {:ok, _context, _result}} ->
        notify_session_updated(data)

      # This control was already acknowledged. Bind a terminal to its source.
      {{:control, entry}, {:error, reason}} ->
        _ = commit_session_compact_hard_failure(data, entry, reason)

        Logger.warning(
          "internal session #{data.agent_id}/#{data.session_id} handover control failed: #{inspect(reason)}"
        )

      {_round, {:error, reason}} ->
        Logger.info(
          "internal session #{data.agent_id}/#{data.session_id} handover did not commit: #{inspect(reason)}"
        )

      {_round, _ok} ->
        :ok
    end

    ctx = %{ctx | data: data, rev: data.revision}
    answer(ctx, driver, :ok)
  end

  # ---- the end of a step ----

  # The owner retains what the step left behind and applies the step's end.
  defp conclude({effect, ctx, driver}) do
    data = ctx.data

    case effect do
      :idle ->
        retain(data, ctx.rev)

      :reprocess ->
        data |> retain(ctx.rev) |> request_process()

      # A model call is running; the driver continues when it answers.
      :await ->
        emitted? =
          if not ctx.handover_shadow_logged? and is_map(ctx.pending_handover_eval) do
            Handover.emit_shadow_eval(ctx.pending_handover_eval)
            true
          else
            ctx.handover_shadow_logged?
          end

        data = retain(data, ctx.rev)
        "model" = driver["phase"]

        pending_llm =
          data.pending_llm
          |> Map.put(:driver, driver)
          |> Map.put(:handover_shadow_logged?, emitted?)

        %{data | pending_llm: pending_llm}

      {:apply_recovery, recovery} ->
        apply_recovery(ctx, recovery).data

      {:fast_end, _outcome} ->
        retain(data, ctx.rev)

      {:recovery_failure, stage, reason} ->
        Logger.warning(
          "internal session #{data.agent_id}/#{data.session_id} #{stage} failed: #{inspect(reason)}"
        )

        apply_session_recovery(
          forget(data),
          Recovery.failure(data.session_recovery, stage, reason)
        )

      {:activation_error, reason} ->
        apply_session_recovery(
          forget(data),
          Recovery.round_failure(data.session_recovery, reason)
        )

      {:round_failure, reason} ->
        round_failure(ctx, reason)
    end
  end

  defp round_failure(%{llm: %{pending: pending}} = ctx, reason) do
    data = ctx.data

    Logger.warning(
      "internal session #{data.agent_id}/#{data.session_id} llm response failed: #{inspect(reason)}"
    )

    context = %{agent_id: data.agent_id, session_id: data.session_id}
    _ = TrajectoryEval.Runner.maybe_eval_async(context, data.session_id, {:error, reason})

    data
    |> forget()
    |> apply_session_recovery(Recovery.handoff(pending, reason))
    |> reply_direct_round_waiter({:error, reason})
  end

  defp round_failure(ctx, reason) do
    data = ctx.data
    _ = if ctx.host, do: Round.round_failed(ctx.host, reason)

    Logger.warning(
      "internal session #{data.agent_id}/#{data.session_id} round failed: #{inspect(reason)}"
    )

    context = %{agent_id: data.agent_id, session_id: data.session_id}
    _ = TrajectoryEval.Runner.maybe_eval_async(context, data.session_id, {:error, reason})

    reconciliation = Recovery.round_failure(data.session_recovery, reason)
    data = apply_session_recovery(forget(data), reconciliation)

    if reconciliation.action == :error do
      :ok = SalixAgent.ActivityEvent.idle(data.agent_id, data.session_id)
    end

    data
  end

  # The processing entry that follows a delivery consults the agent's control
  # record (the Router check, the round's reply policy). Reading it while the
  # delivery commit is in flight takes that round trip off the path to the
  # model request; the entry's read scope starts from the prefetched record.
  defp start_control_prefetch(%{control_prefetch: nil} = data) do
    agent_id = data.agent_id

    task =
      SystemsRuntime.TaskSupervisor.async_nolink(SalixAgent.TaskSup, fn ->
        SalixAgent.Control.get_record(agent_id)
      end)

    %{data | control_prefetch: task}
  rescue
    _ -> data
  catch
    :exit, _ -> data
  end

  defp start_control_prefetch(data), do: data

  defp join_control_prefetch(%{control_prefetch: {:done, result}} = data),
    do: {control_prefetch_seed(data.agent_id, result), %{data | control_prefetch: nil}}

  defp join_control_prefetch(%{control_prefetch: %Task{} = task} = data) do
    data = %{data | control_prefetch: nil}

    case SystemsClock.yield(task, @control_prefetch_join_ms) ||
           SystemsRuntime.Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> {control_prefetch_seed(data.agent_id, result), data}
      _late -> {%{}, data}
    end
  end

  defp join_control_prefetch(data), do: {%{}, data}

  defp control_prefetch_seed(agent_id, {:ok, record}) when is_map(record),
    do: %{{:record, SalixStore.Keys.ctl_agent(agent_id)} => {:ok, record}}

  defp control_prefetch_seed(_agent_id, _failed), do: %{}

  # A committed delivery into a cold actor starts the round configuration
  # build now, so its catalog, skill and plugin reads overlap the activation
  # commits that precede the first model request. The catalog context is the
  # same platform the activation derives from the session.
  defp prewarm_round_config({:ok, :committed}, %{revision: %Revision{state: session}} = data) do
    build = round_snapshot_builder(data.agent_id, round_config_context(session))

    %{
      data
      | round_config_cache: SalixAgent.RoundConfigCache.prewarm(data.round_config_cache, build)
    }
  end

  defp prewarm_round_config(_result, data), do: data

  # A build the delivery facade started for this agent is adopted first;
  # materialization applies this session's platform to either.
  defp round_snapshot_builder(agent_id, context) do
    catalog_context = Map.take(context, [:platform])

    fn ->
      SalixAgent.RoundConfigPrewarm.take(agent_id, fn ->
        SalixAgent.RoundConfig.build_round_snapshot(agent_id, catalog_context)
      end)
    end
  end

  defp prefetch_round_refresh(
         %{
           round_config_cache: %{current: %{role: role} = snapshot},
           revision: %Revision{state: session}
         } = data
       )
       when role == "router" or (role == "worker" and data.quick_cua == true) do
    SalixAgent.RoundConfig.prefetch_round_refresh(
      data.agent_id,
      snapshot,
      round_config_context(session)
    )
  end

  defp prefetch_round_refresh(_data), do: :ok

  defp resolve_round_config(data, projected, _previous) do
    data = cancel_screen_idle(data)
    context = round_config_context(projected)
    miniskill_deadline = SystemsClock.monotonic_time(:millisecond) + 1_000

    case SalixAgent.RoundConfigCache.begin_round(
           data.round_config_cache,
           round_snapshot_builder(data.agent_id, context)
         ) do
      {:ok, snapshot, cache} ->
        direct = SalixAgent.RoundConfig.quick_cua_worker?(snapshot.role, context)

        mode =
          if data.quick_cua == :closed or
               (direct and SalixAgent.RoundConfig.quick_cua_closed?(context)),
             do: :closed,
             else: direct

        data = %{data | round_config_cache: cache, quick_cua: mode}

        miniskills =
          unless direct do
            SalixAgent.MiniskillSelector.start(
              projected,
              snapshot.session_config,
              data.agent_id,
              data.session_id,
              miniskill_deadline
            )
          end

        with {:ok, snapshot} <-
               SalixAgent.RoundConfig.join_round_refresh(data.agent_id, snapshot, context),
             {:ok, config} <-
               SalixAgent.RoundConfig.materialize_round_snapshot(
                 data.agent_id,
                 snapshot,
                 context
               ) do
          event =
            miniskills && SalixAgent.MiniskillSelector.finish(miniskills, config.session_config)

          config = put_in(config.session_config[:miniskill_timing], event && event["timing"])

          {:ok, Map.put(config, :miniskill_event, event),
           %{data | round_config_cache: %{cache | current: snapshot}}}
        else
          {:error, reason} ->
            if miniskills,
              do: SalixAgent.MiniskillSelector.finish(miniskills, snapshot.session_config)

            {:error, reason, data}
        end

      {:error, reason, cache} ->
        {:error, reason, %{data | round_config_cache: cache}}
    end
  end

  defp write_miniskills(ctx, %{miniskill_event: %{} = event}) do
    session = ctx.rev.state

    messages =
      SalixAgent.MiniskillSelector.runtime_messages(
        event,
        InternalSession.session_id(session),
        InternalSession.next_message_id(session)
      )

    with {:ok, revision} <-
           InternalSessionStore.write_revision(ctx.rev, [event | messages]) do
      {:ok, %{ctx | rev: revision, data: retain(ctx.data, revision)}}
    else
      {:error, reason} -> {:error, reason, ctx}
    end
  end

  defp write_miniskills(ctx, _), do: {:ok, ctx}

  # The round configuration receives plain data, never the session itself:
  # identity, platform, the admitted source ids, and the current turn's
  # trusted origins, which tool disclosure needs to see a Task-delegated
  # grant. One projection serves every configuration path.
  defp round_config_context(session) when InternalSession.is_session(session),
    do: SalixAgent.RoundConfig.round_session_context(session)

  defp run_session_activation(data, revision, args) do
    {result, committed, checkpoint} =
      InternalSession.Command.run(
        data.agent_id,
        data.session_id,
        revision,
        :activate,
        args,
        data.session_checkpoint
      )

    data = %{data | session_checkpoint: checkpoint}

    case result do
      :ok -> {:ok, retain(data, committed), committed}
      {:error, reason} -> {:error, reason, data}
    end
  end

  # The kernel reads the wait-extension ceiling from configuration.
  defp loop_facts, do: InternalSession.activation_facts()

  defp cancel_llm_retry_timer(%{llm_retry_timer: nil} = data), do: data

  defp cancel_llm_retry_timer(%{llm_retry_timer: {_token, timer}} = data) do
    SystemsClock.cancel_timer(timer)
    %{data | llm_retry_timer: nil}
  end

  defp schedule_llm_retry(data, retry_at) do
    data = cancel_llm_retry_timer(data)
    token = SystemsRuntime.Proc.make_ref()

    timer =
      SystemsClock.send_after(
        SystemsRuntime.Proc.self(),
        {:llm_retry, token},
        max(0, retry_at - SystemsClock.system_time(:millisecond))
      )

    %{data | llm_retry_timer: {token, timer}}
  end

  defp canonical_router_session?(data) do
    with {:ok, %{"role" => "router"} = agent} <- SalixAgent.Control.get(data.agent_id),
         {:ok, session_id} <- SalixStore.RuntimeIds.persisted_router_session_id(agent) do
      session_id == data.session_id
    else
      _ -> false
    end
  end

  defp log_wait_extended(agent_id, session_id, wait, path) do
    CommaLog.log("wait_timeout_extended", %{
      agent_id: agent_id,
      session_id: session_id,
      wait_id: wait["wait_id"],
      extended_from: wait["extended_from"],
      extensions: wait["extensions"],
      timeout_seconds: wait["timeout_seconds"],
      path: path
    })
  end

  defp prepare_session_activation(data, %Revision{} = revision) do
    run_session_activation(data, revision, {[], 0, nil, false})
  end

  defp maybe_put_prepared_activation(opts, nil), do: opts

  defp maybe_put_prepared_activation(opts, prepared),
    do: Keyword.put(opts, :prepared_activation, prepared)

  defp maybe_put_activation_started(opts, nil), do: opts

  defp maybe_put_activation_started(opts, started_ms) when is_integer(started_ms),
    do: Keyword.put(opts, :activation_started_ms, started_ms)

  defp reply_direct_round_waiter(%{direct_round_waiter: nil} = data, _result), do: data

  defp reply_direct_round_waiter(%{direct_round_waiter: from} = data, result) do
    SystemsRuntime.Server.reply(from, result)
    %{data | direct_round_waiter: nil}
  end

  # A wake is level-triggered state, not a one-shot mailbox edge. Keep the bit
  # set while a dependency or retry fence parks the actor, and place at most
  # one process message in the mailbox once that fence clears.
  defp request_process(data) do
    data
    |> Map.put(:wake_pending, true)
    |> maybe_schedule_process()
  end

  defp maybe_schedule_process(data) do
    data =
      if map_size(data.source_waiters) > 0 and not source_admission_blocked?(data) do
        Enum.each(data.source_waiters, fn {{owner, source}, _} ->
          SystemsRuntime.Proc.send(owner, {:retry_conversation_source, source})
        end)

        %{data | source_waiters: %{}}
      else
        data
      end

    schedule_process(data)
  end

  defp schedule_process(%{wake_pending: true, process_scheduled: false} = data) do
    if process_blocked?(data) do
      data
    else
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), :process)
      %{data | process_scheduled: true}
    end
  end

  defp schedule_process(data), do: data

  defp process_blocked?(data) do
    is_map(data.pending_llm) or
      not is_nil(data.session_retry_timer) or not is_nil(data.admission_retry_timer)
  end

  # An in-flight model owns a prompt snapshot, not the input queue. Admit
  # the bounded Conversation suffix while it runs so the next activation
  # can materialize the accumulated reports. An unresolved commit/recovery
  # still defers admission to its existing retry path.
  defp source_admission_blocked?(data) do
    not is_nil(data.session_retry_timer) or
      match?(%Revision{pending: pending} when not is_nil(pending), data.revision)
  end

  defp noreply(data) do
    data = maybe_schedule_process(data)
    {:noreply, maybe_release_direct_screen_if_quiescent(data), :infinity}
  end

  defp reply(response, data) do
    data = maybe_schedule_process(data)

    data =
      case response do
        {:ok, _, :round_boundary} -> cancel_screen_idle(data)
        {:ok, _, {:llm_pending, _}} -> cancel_screen_idle(data)
        {:ok, _, {:async_tools_started, _}} -> cancel_screen_idle(data)
        _ -> maybe_release_direct_screen_if_quiescent(data)
      end

    {:reply, response, data, :infinity}
  end

  defp maybe_release_direct_screen_if_quiescent(data) do
    cond do
      not SalixAgent.DirectScreenComputerUse.session_tracked?(data.agent_id, data.session_id) ->
        cancel_screen_idle(data)

      data.quick_cua == :closed ->
        release_direct_screen(data)

      data.quick_cua == true and is_nil(data.revision) and idle?(data) ->
        release_direct_screen(data)

      not direct_screen_quiescent?(data) ->
        cancel_screen_idle(data)

      data.quick_cua != true ->
        release_direct_screen(data)

      data.screen_idle_timer != nil ->
        data

      true ->
        # One timer per idle call with a lease. Read-only messages never extend it.
        token = SystemsRuntime.Proc.make_ref()

        ms =
          case SystemsRuntime.get_env(:salix_agent, :quick_cua_idle_ms) do
            n when is_integer(n) and n in 1..90_000 -> n
            _ -> 90_000
          end

        timer = SystemsClock.send_after(SystemsRuntime.Proc.self(), {:screen_idle, token}, ms)
        %{data | screen_idle_timer: {token, timer}}
    end
  end

  defp cancel_screen_idle(%{screen_idle_timer: nil} = data), do: data

  defp cancel_screen_idle(%{screen_idle_timer: {_, timer}} = data) do
    SystemsClock.cancel_timer(timer)
    %{data | screen_idle_timer: nil}
  end

  defp release_direct_screen(data) do
    data = cancel_screen_idle(data)

    SalixAgent.DirectScreenComputerUse.release_session(
      data.agent_id,
      data.session_id,
      actor_pid: SystemsRuntime.Proc.self()
    )

    if data.quick_cua == true, do: %{data | quick_cua: false}, else: data
  end

  @direct_screen_passive_work_reasons MapSet.new([
                                        "wait_deadline",
                                        "external_callback_tool_call",
                                        "capability_deadline"
                                      ])

  defp maybe_release_direct_screen_on_terminal_error(%{quick_cua: true} = data),
    do: release_direct_screen(data)

  defp maybe_release_direct_screen_on_terminal_error(
         %{
           wake_pending: false,
           process_scheduled: false,
           pending_llm: nil,
           llm_retry_timer: nil,
           session_retry_timer: nil,
           admission_retry_timer: nil,
           pending_async_tools: pending,
           pending_async_tool_commits: commits
         } = data
       )
       when map_size(pending) == 0 and map_size(commits) == 0,
       do: release_direct_screen(data)

  defp maybe_release_direct_screen_on_terminal_error(data), do: data

  defp direct_screen_quiescent?(%{
         wake_pending: false,
         process_scheduled: false,
         pending_llm: nil,
         llm_retry_timer: nil,
         session_retry_timer: nil,
         admission_retry_timer: nil,
         pending_async_tools: pending,
         pending_async_tool_commits: commits,
         revision: revision
       })
       when map_size(pending) == 0 and map_size(commits) == 0 do
    case revision do
      %Revision{pending: pending_commit} when not is_nil(pending_commit) ->
        false

      %Revision{state: state} ->
        is_nil(InternalSession.llm_retry_at_ms(state)) and
          Enum.all?(
            InternalSession.work_reasons(state),
            &MapSet.member?(@direct_screen_passive_work_reasons, &1)
          )

      _ ->
        false
    end
  end

  defp direct_screen_quiescent?(_data), do: false

  defp idle?(%{llm_retry_timer: timer}) when not is_nil(timer), do: false

  defp idle?(%{session_retry_timer: timer}) when not is_nil(timer), do: false

  defp idle?(%{admission_retry_timer: timer}) when not is_nil(timer), do: false

  defp idle?(%{
         wake_pending: false,
         process_scheduled: false,
         pending_llm: nil,
         pending_async_tools: pending,
         pending_async_tool_commits: commits,
         ssh_sessions: ssh_sessions
       })
       when map_size(pending) == 0 and map_size(commits) == 0,
       do: not SalixAgent.SSH.Sessions.live?(ssh_sessions)

  defp idle?(_data), do: false

  defp keepalive_idle?(%{
         wake_pending: false,
         process_scheduled: false,
         pending_llm: nil,
         llm_retry_timer: nil,
         session_retry_timer: nil,
         admission_retry_timer: nil
       }),
       do: true

  defp keepalive_idle?(_data), do: false

  defp keepalive_eligible?(data) do
    keepalive_idle?(data) and
      case data.prompt_cache_keepalive.scope do
        :idle ->
          true

        :async_wait ->
          map_size(data.pending_async_tools) > 0 or
            map_size(data.pending_async_tool_commits) > 0

        _ ->
          false
      end
  end

  defp cancel_prompt_cache_keepalive(data) do
    %{data | prompt_cache_keepalive: PromptCacheKeepalive.cancel(data.prompt_cache_keepalive)}
  end

  defp maybe_arm_prompt_cache_keepalive(data, %{pending: pending, response: response}, outcome) do
    case keepalive_scope(pending[:role], outcome) do
      :none ->
        cancel_prompt_cache_keepalive(data)

      scope ->
        keepalive =
          PromptCacheKeepalive.arm(
            data.prompt_cache_keepalive,
            pending,
            response,
            %{
              agent_id: data.agent_id,
              session_id: data.session_id,
              scope: scope,
              generation: generation_of(data)
            }
          )

        %{data | prompt_cache_keepalive: keepalive}
    end
  end

  defp maybe_arm_prompt_cache_keepalive(data, _llm, _outcome),
    do: cancel_prompt_cache_keepalive(data)

  defp maybe_schedule_standing_memory(data, %{pending: %{role: "router"}}, :final) do
    settled_seq = last_seq_of(data)

    if is_integer(settled_seq) and settled_seq > 0 do
      _ =
        SalixAgent.StandingMemory.Scheduler.schedule(
          data.agent_id,
          data.session_id,
          settled_through_seq: settled_seq
        )

      %{
        data
        | standing_memory_settled_seq: max(data.standing_memory_settled_seq || 0, settled_seq)
      }
    else
      data
    end
  end

  defp maybe_schedule_standing_memory(data, _llm, _outcome), do: data

  defp last_seq_of(%{revision: %Revision{state: state}}) when not is_nil(state),
    do: InternalSession.get(state, :last_seq) || 0

  defp last_seq_of(_data), do: 0

  defp generation_of(%{revision: %Revision{state: state}}) when not is_nil(state),
    do: InternalSession.get(state, :summary_sequence) || 0

  defp generation_of(_data), do: nil

  defp keepalive_scope("router", :final), do: :idle
  defp keepalive_scope("router", {:async_tools_started, _}), do: :idle
  defp keepalive_scope(_role, {:async_tools_started, _}), do: :async_wait
  defp keepalive_scope(_role, _outcome), do: :none

  defp apply_session_recovery(data, reconciliation) do
    data
    |> forget_unless_continuing(reconciliation)
    |> do_apply_session_recovery(reconciliation)
  end

  # A settlement, retry, or failure leaves the durable outcome of the last
  # write uncertain or behind a plain store write; the next entry reads.
  defp forget_unless_continuing(data, %Recovery{action: :continue}), do: data
  defp forget_unless_continuing(data, _reconciliation), do: forget(data)

  defp do_apply_session_recovery(data, %Recovery{action: :retry, checkpoint: checkpoint}),
    do: schedule_session_retry(data, checkpoint)

  defp do_apply_session_recovery(data, %Recovery{action: :settled}) do
    :ok = SalixAgent.ActivityEvent.idle(data.agent_id, data.session_id)
    notify_session_updated(data)

    data |> reset_session_retry() |> request_process()
  end

  defp do_apply_session_recovery(data, %Recovery{action: :continue, checkpoint: checkpoint})
       when not is_nil(checkpoint) do
    cancel_session_retry_timer(data) |> Map.put(:session_recovery, checkpoint)
  end

  defp do_apply_session_recovery(data, %Recovery{action: :error}) do
    data = reset_session_retry(data)
    maybe_release_direct_screen_on_terminal_error(data)
  end

  defp do_apply_session_recovery(data, %Recovery{}),
    do: reset_session_retry(data)

  defp schedule_session_retry(
         %{session_retry_timer: {_token, _ref}, session_recovery: checkpoint} = data,
         checkpoint
       ),
       do: data

  defp schedule_session_retry(data, checkpoint) do
    data =
      if data.session_recovery in [nil, checkpoint],
        do: cancel_session_retry_timer(data),
        else: reset_session_retry(data)

    arm_session_retry(data, checkpoint, min(data.session_retry_attempt + 1, 32))
  end

  # The Tenant's slots are all taken. The speculative call of an overlapped
  # activation is asked again once the activation is durable; after that
  # call the session waits for a slot notification or a bounded retry.
  # Capacity waits do not block durable input admission. A running model
  # ends the refusal streak, independently of storage recovery.
  defp refused_admission(data, :speculative), do: data

  defp refused_admission(data, _kind) do
    refusals = min(data.admission_refusals + 1, 32)
    data = cancel_admission_retry(%{data | admission_refusals: refusals})
    token = SystemsRuntime.Proc.make_ref()

    timer_ref =
      SystemsClock.send_after(
        SystemsRuntime.Proc.self(),
        {:admission_retry, token},
        retry_delay_ms(refusals)
      )

    # Registration checks capacity atomically, including a slot that became
    # free after the failed dispatch. A full watch set retains the timer.
    _ =
      SalixAgent.DependencyAdmission.watch_capacity(
        SalixStore.Ids.tenant_id_from_agent!(data.agent_id),
        :llm,
        token
      )

    %{data | admission_retry_timer: {token, timer_ref}}
  end

  defp cancel_admission_retry(%{admission_retry_timer: nil} = data), do: data

  defp cancel_admission_retry(%{admission_retry_timer: {token, timer_ref}} = data) do
    SystemsClock.cancel_timer(timer_ref)
    SalixAgent.DependencyAdmission.cancel_capacity_watch(token)
    %{data | admission_retry_timer: nil}
  end

  defp arm_session_retry(data, checkpoint, attempt) do
    token = SystemsRuntime.Proc.make_ref()

    timer_ref =
      SystemsClock.send_after(
        SystemsRuntime.Proc.self(),
        {:session_retry, token},
        retry_delay_ms(attempt)
      )

    %{
      data
      | session_retry_timer: {token, timer_ref},
        session_retry_attempt: attempt,
        session_recovery: checkpoint
    }
  end

  defp retry_delay_ms(attempt) do
    exponent = min(attempt - 1, 16)
    min(@session_retry_max_ms, @session_retry_base_ms * Integer.pow(2, exponent))
  end

  defp reset_session_retry(data) do
    data = cancel_session_retry_timer(data)
    %{data | session_retry_attempt: 0, session_recovery: nil}
  end

  defp cancel_session_retry_timer(data) do
    case data.session_retry_timer do
      {_token, timer_ref} -> SystemsClock.cancel_timer(timer_ref)
      nil -> :ok
    end

    %{
      data
      | session_retry_timer: nil
    }
  end

  # A fired wait timer: the kernel's loop delivers the timeout, or re-arms the
  # wait while its delegate is still busy without waking the model. The
  # effects need only the session's identity.
  defp commit_inbound_wait_timeout(agent_id, session_id, entry) do
    payload = inbound_payload(entry)
    wait_id = payload[:wait_id] || payload["wait_id"]
    event = {:wait_timeout, wait_id, inbound_source_message_id(entry), loop_facts()}
    data = %__MODULE__{agent_id: agent_id, session_id: session_id}

    case InternalSessionStore.read_revision(agent_id, session_id) do
      {:ok, revision} ->
        data
        |> driven(revision, :wait_timeout, %{result: {:ok, :ignored}})
        |> run({:loop, nil, event})
        |> wait_timeout_result(agent_id, session_id)
        |> log_wait_timeout_failure(agent_id, session_id)

      {:error, :not_found} ->
        {:ok, :ignored}

      {:error, _} = err ->
        err
    end
  end

  defp wait_timeout_result({{:loop_end, {:stop, :committed}}, %{result: {:ok, _}}, _}, a, s),
    do: notify_control_result({:ok, :committed}, a, s)

  defp wait_timeout_result({{:loop_end, {:stop, _}}, ctx, _driver}, _a, _s), do: ctx.result

  defp wait_timeout_result({{:round_failure, reason}, _ctx, _driver}, _a, _s),
    do: {:error, reason}

  defp log_wait_timeout_failure({:error, reason} = err, agent_id, session_id) do
    Logger.warning(
      "internal session #{agent_id}/#{session_id} wait timeout failed: #{inspect(reason)}"
    )

    err
  end

  defp log_wait_timeout_failure(result, _agent_id, _session_id), do: result

  defp commit_control_delivery(agent_id, session_id, entry) do
    payload = inbound_payload(entry)

    case payload[:kind] || payload["kind"] do
      "session_create" ->
        with {:ok, _session} <-
               InternalSessionStore.ensure(agent_id, session_id, session_created_attrs(payload)) do
          {:ok, :committed}
        end

      "session_update" ->
        update =
          %{
            "type" => "session_update",
            "session_id" => session_id,
            "name" => payload[:name] || payload["name"],
            "hidden" => payload[:hidden] || payload["hidden"],
            # Auto-title deliveries (SalixAgent.Titles) set if_unnamed so a
            # concurrent user rename wins at apply time.
            "if_unnamed" => payload[:if_unnamed] || payload["if_unnamed"],
            "updated_at" => payload[:updated_at] || payload["updated_at"]
          }
          |> put_handover_choice(payload)

        with {:ok, _session} <- InternalSessionStore.commit(agent_id, session_id, [update]) do
          {:ok, :committed}
        end

      "session_fork" ->
        case fork_internal_session(
               agent_id,
               payload[:source_session_id] || payload["source_session_id"],
               session_id,
               %{
                 "message_id" => payload[:message_id] || payload["message_id"],
                 "name" => payload[:name] || payload["name"],
                 "created_at" => payload[:created_at] || payload["created_at"]
               }
             ) do
          {:ok, _session} -> {:ok, :committed}
          {:error, :exists} -> {:ok, :committed}
          {:error, _} = err -> err
        end

      "session_compact" ->
        stage_session_compact_control(entry)

      "session_log" ->
        commit_session_log_control(agent_id, session_id, entry, payload)

      kind ->
        {:error, {:unsupported_internal_session_control, kind}}
    end
  end

  defp commit_session_log_control(agent_id, session_id, entry, _payload) do
    with {:ok, revision} <- InternalSessionStore.read_or_new_revision(agent_id, session_id) do
      {result, _revision, _checkpoint} =
        InternalSession.Command.run(agent_id, session_id, revision, :log, entry)

      result
    end
  end

  defp stage_session_compact_control(entry) do
    case inbound_source_message_id(entry) do
      source when is_binary(source) and source != "" ->
        SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:run_session_compact, entry})
        {:ok, :committed}

      _ ->
        {:error, :missing_session_compact_source_message_id}
    end
  end

  defp commit_session_compact_hard_failure(data, entry, reason) do
    case inbound_source_message_id(entry) do
      source when is_binary(source) and source != "" ->
        case Handover.commit_hard_failure_result(
               data.agent_id,
               data.session_id,
               source,
               reason
             ) do
          {:ok, _result} ->
            notify_session_updated(data)
            :ok

          {:error, commit_reason} ->
            Logger.warning(
              "internal session #{data.agent_id}/#{data.session_id} failed to persist compact hard failure result: #{inspect(commit_reason)}"
            )

            {:error, commit_reason}
        end

      _ ->
        {:error, :missing_session_compact_source_message_id}
    end
  end

  defp fork_internal_session(agent_id, source_session_id, target_session_id, attrs)
       when is_binary(source_session_id) and is_binary(target_session_id) and is_map(attrs) do
    with {:ok, source_session} <- InternalSessionStore.read(agent_id, source_session_id) do
      seed_internal_session(agent_id, source_session, target_session_id, attrs)
    end
  end

  defp fork_internal_session(_agent_id, _source_session_id, _target_session_id, _attrs),
    do: {:error, :bad_session_fork}

  defp seed_internal_session(agent_id, source_session, target_session_id, attrs) do
    with {:ok, attrs} <- resolve_fork_inline_results(agent_id, source_session, attrs),
         {:ok, target} <-
           InternalSession.fork(source_session, target_session_id, attrs),
         :ok <- InternalSessionStore.seed(agent_id, target) do
      InternalSessionStore.read(agent_id, target_session_id)
    end
  end

  # Live-referenced results already archived at the source need a chunk read
  # before the pure fork copy can carry them (the covered-but-unarchived
  # remainder resolves inside fork_from itself).
  defp resolve_fork_inline_results(agent_id, source_session, attrs) do
    source_session
    |> InternalSession.fork_inline_result_seqs(attrs)
    |> Enum.reduce_while({:ok, []}, fn seq, {:ok, acc} ->
      case InternalSessionStore.fetch_archived_record(
             agent_id,
             InternalSession.session_id(source_session),
             source_session,
             seq
           ) do
        {:ok, record} -> {:cont, {:ok, [record | acc]}}
        {:error, reason} -> {:halt, {:error, {:fork_inline_resolve_failed, seq, reason}}}
      end
    end)
    |> case do
      {:ok, inline} -> {:ok, Map.put(attrs, :inline_results, inline)}
      {:error, _} = err -> err
    end
  end

  # ---- external-runtime input (CMFT) ----
  #
  # One durable fence over the owner's resident revision for every step:
  # `{:ack, bound}` ends the turns `bound` names with the kernel's own `ack`,
  # and `:handover` starts a context generation past the acknowledged window.
  # Each counts from the revision the previous step wrote, after any
  # activation this actor fenced. A step that does not apply writes nothing;
  # the result names the last one.
  defp settle_external_input(data, steps, retry? \\ true) do
    with {:ok, revision, data} <- owned_revision(data),
         {:ok, written, outcome} <- external_input_writes(revision, steps) do
      if written == revision do
        {{:ok, outcome}, data}
      else
        case InternalSessionStore.durable_fence(data.agent_id, data.session_id, written) do
          {:ok, committed} ->
            SalixAgent.Notifier.notify(data.agent_id, {:session_updated, data.session_id})
            SessionActivity.notify(data.agent_id, data.session_id)
            {{:ok, committed.state}, retain(data, committed)}

          # A write through the plain store API since this revision was
          # retained: count again from the stored one.
          {:error, {:stale_revision, _}} when retry? ->
            settle_external_input(forget(data), steps, false)

          error ->
            {error, forget(data)}
        end
      end
    else
      {:error, _} = error -> {error, forget(data)}
    end
  end

  defp external_input_writes(revision, steps) do
    Enum.reduce_while(steps, {:ok, revision, :nothing_queued}, fn step, {:ok, current, _} ->
      case external_input_step(current.state, step) do
        {:write, events, opts, outcome} ->
          case InternalSessionStore.write_revision(current, events, opts) do
            {:ok, written} -> {:cont, {:ok, written, outcome}}
            {:error, _} = error -> {:halt, error}
          end

        {:skip, outcome} ->
          {:cont, {:ok, current, outcome}}
      end
    end)
  end

  # An external runtime keeps its own context and never starts a context
  # generation of this Session. Without one, every acknowledged input stays in
  # the window, and a read of the Session hydrates every archived segment
  # since the Session started. The kernel starts a generation after the
  # acknowledged input past the newest `keep` once more than `over` are
  # acknowledged (`external_handover`); the current turn stays in the window,
  # and the archive keeps the history.
  @external_window {16, 32}

  # Never while the Session is busy or holds input that would wake the cloud
  # loop: those turns are the cloud loop's to end.
  defp external_input_step(session, {:ack, bound}) do
    cond do
      InternalSession.status(session) not in [:idle, "idle"] ->
        {:skip, :session_busy}

      InternalSession.has_unprocessed_stable_work?(session) ->
        {:skip, :cloud_input_pending}

      true ->
        last_ack = InternalSession.last_ack_message_id(session) || 0
        messages = session |> InternalSession.get(:messages) |> List.wrap()

        unacked =
          Enum.filter(messages, &(is_integer(message_id(&1)) and message_id(&1) > last_ack))

        case external_ack_hwm(unacked, bound) do
          hwm when is_integer(hwm) and hwm > last_ack ->
            event = %{
              "type" => "ack",
              "session_id" => InternalSession.session_id(session),
              "last_ack_message_id" => hwm
            }

            # The external runtime answers the people of the turn it took: their
            # requests get that outcome first, so the ACK is not fenced.
            {:write, InternalSession.query(session, :external_ack_events, hwm) ++ [event], [],
             :acknowledged}

          _ ->
            {:skip, :within_bound}
        end
    end
  end

  defp external_input_step(session, :handover) do
    if InternalSession.status(session) not in [:idle, "idle"] or
         InternalSession.has_unprocessed_stable_work?(session) do
      {:skip, :session_busy}
    else
      case InternalSession.query(session, :external_handover, @external_window) do
        [] -> {:skip, :within_window}
        events -> {:write, events, [], :handed_over}
      end
    end
  end

  defp external_ack_hwm(unacked, %{before_ms: before_ms}) when is_integer(before_ms) do
    unacked
    |> Enum.filter(&(delivered_ms(&1) < before_ms))
    |> Enum.map(&message_id/1)
    |> Enum.max(fn -> nil end)
  end

  defp external_ack_hwm(_unacked, _bound), do: nil

  defp delivered_ms(message) do
    case Map.get(message, :delivered_at_ms) || Map.get(message, "delivered_at_ms") do
      ms when is_integer(ms) ->
        ms

      _ ->
        case Map.get(message, :created_at) || Map.get(message, "created_at") do
          s when is_integer(s) -> s * 1000
          _ -> 0
        end
    end
  end

  defp message_id(message) when is_map(message) do
    case Map.get(message, :id) || Map.get(message, "id") do
      id when is_integer(id) -> id
      _ -> nil
    end
  end

  defp message_id(_message), do: nil

  defp commit_transcript_seed(agent_id, session_id, event) do
    with {:ok, before} <- InternalSessionStore.ensure(agent_id, session_id, %{}),
         {:ok, session} <- InternalSessionStore.commit(agent_id, session_id, [stringify(event)]) do
      {:ok, session, InternalSession.total_message_count(before)}
    end
  end

  defp notify_control_result({:ok, :committed} = result, agent_id, session_id) do
    SalixAgent.Notifier.notify(agent_id, {:session_updated, session_id})
    SessionActivity.notify(agent_id, session_id)
    result
  end

  defp notify_control_result(result, _agent_id, _session_id), do: result

  defp notify_session_result({:ok, _session, _before_count} = result, agent_id, session_id) do
    SalixAgent.Notifier.notify(agent_id, {:session_updated, session_id})
    SessionActivity.notify(agent_id, session_id)
    result
  end

  defp notify_session_result({:ok, _session} = result, agent_id, session_id) do
    SalixAgent.Notifier.notify(agent_id, {:session_updated, session_id})
    SessionActivity.notify(agent_id, session_id)
    result
  end

  defp notify_session_result(result, _agent_id, _session_id), do: result

  # The owner admits and commits a delivery against its resident revision and
  # retains the native revision that the commit returns, including first creation.
  defp admit_conversation(data, entry) do
    if source_admission_blocked?(data) do
      observe_admission_blocked(data)
      {{:error, :source_busy}, data}
    else
      case owned_revision(data) do
        {:ok, revision, data} ->
          stage_conversation(data, entry, revision)

        {:error, :not_found} ->
          case read_revision_or_new(data.agent_id, data.session_id, inbound_payload(entry)) do
            {:ok, revision} -> stage_conversation(data, entry, revision)
            error -> {error, forget(data)}
          end

        error ->
          {error, forget(data)}
      end
    end
  end

  defp stage_conversation(data, entry, revision) do
    case InternalSession.Command.run(
           data.agent_id,
           data.session_id,
           revision,
           :stage_conversation,
           {entry, is_nil(revision.revision)}
         ) do
      {{:ok, :staged, events}, staged, _} ->
        data = retain(data, staged)

        if process_blocked?(data) do
          finish_conversation_admission(data, events)
        else
          data = %{data | activation_started_ms: SalixAgent.PhaseTelemetry.now_ms()}

          # Only an available loop activates the new input. Pending model
          # completion must retain its original activation and source scope.
          case span(:salix_session_activation, fn ->
                 data |> driven(staged, :admission) |> run(:activate_fast)
               end) do
            {{:activation_error, reason}, ctx, _driver} ->
              {{:error, reason}, forget(ctx.data)}

            step ->
              finish_conversation_admission(conclude(step), events)
          end
        end

      {{:error, {:stale_revision, current}} = error, _revision, _} ->
        fields =
          SalixAgent.DeliveryTelemetry.identity(data.agent_id, data.session_id)
          |> Map.merge(%{cached_revision: revision.revision, current_revision: current})

        data = forget(data)
        SalixAgent.DeliveryTelemetry.emit(:revision_conflict, :stale_revision, 0, fields)
        # Archive publication can advance the SQL revision without changing
        # business state. The next admission must load that newer revision.
        {error, data}

      {result, _revision, _} ->
        {result, data}
    end
  end

  defp finish_conversation_admission(data, events) do
    # Even an idle or deferred activation must durably admit the source.
    # No source acknowledgment can escape with a working-only revision.
    with {:ok, revision, data} <- owned_revision(data),
         {:ok, committed} <-
           InternalSessionStore.durable_fence(data.agent_id, data.session_id, revision) do
      observe_committed_inputs(data, events)
      SalixAgent.RouterRequestMonitor.enqueued(data.agent_id, data.session_id, events)

      if is_map(data.pending_llm) do
        SalixAgent.RouterRequestMonitor.started(
          data.agent_id,
          data.session_id,
          InternalSession.current_source_ids(committed.state)
        )
      end

      {{:ok, :activated}, retain(data, committed) |> request_process()}
    else
      error -> {error, forget(data)}
    end
  end

  defp observe_admission_blocked(data) do
    reason =
      cond do
        not is_nil(data.session_retry_timer) -> :session_retry
        true -> :pending_commit
      end

    SalixAgent.DeliveryTelemetry.emit(
      :admission_deferred,
      :source_busy,
      0,
      SalixAgent.DeliveryTelemetry.identity(data.agent_id, data.session_id),
      reason
    )
  end

  defp observe_committed_inputs(data, events) do
    reason =
      cond do
        is_map(data.pending_llm) -> :llm
        not is_nil(data.session_retry_timer) -> :session_retry
        not is_nil(data.admission_retry_timer) -> :model_capacity
        true -> :ready
      end

    for %{"type" => "queue_append", "payload" => payload} <- events do
      SalixAgent.DeliveryTelemetry.emit(
        :admission_committed,
        :ok,
        0,
        SalixAgent.DeliveryTelemetry.identity(
          data.agent_id,
          data.session_id,
          payload["source_message_id"]
        ),
        reason
      )
    end

    :ok
  end

  defp commit_inbound_delivery(%__MODULE__{} = data, entry) do
    payload = inbound_payload(entry)

    case owned_revision(data) do
      {:ok, revision, data} ->
        case commit_inbound_delivery(data.agent_id, data.session_id, entry, revision) do
          {:ok, %Revision{} = committed} -> {{:ok, :committed}, retain(data, committed)}
          {:ok, :duplicate} -> {{:ok, :duplicate}, data}
          {:error, :saturated} -> {{:error, :saturated}, data}
          other -> {other, forget(data)}
        end

      {:error, :not_found} ->
        with {:ok, revision} <- read_revision_or_new(data.agent_id, data.session_id, payload),
             {:ok, %Revision{} = committed} <-
               commit_inbound_delivery(data.agent_id, data.session_id, entry, revision) do
          {{:ok, :committed}, retain(data, committed)}
        else
          other -> {other, forget(data)}
        end

      {:error, _} = error ->
        {error, forget(data)}
    end
  end

  defp commit_inbound_delivery(agent_id, session_id, entry) do
    payload = inbound_payload(entry)

    with {:ok, revision} <- read_revision_or_new(agent_id, session_id, payload) do
      case commit_inbound_delivery(agent_id, session_id, entry, revision) do
        {:ok, %Revision{}} -> {:ok, :committed}
        other -> other
      end
    end
  end

  defp commit_inbound_delivery(agent_id, session_id, entry, revision) do
    {result, committed, _checkpoint} =
      InternalSession.Command.run(
        agent_id,
        session_id,
        revision,
        :input,
        {entry, is_nil(revision.revision)}
      )

    case {result, committed} do
      {{:ok, :committed}, %Revision{}} -> {:ok, committed}
      _ -> result
    end
  end

  defp read_revision_or_new(agent_id, session_id, payload) do
    InternalSessionStore.read_or_new_revision(
      agent_id,
      session_id,
      session_created_attrs(payload)
    )
  end

  defp session_created_attrs(payload) do
    InternalSession.initial_attributes(payload)
  end

  defp begin_async_tool_terminal(data, ref, pending, result) do
    SalixStore.ReadScope.run(fn ->
      prefetch_round_refresh(data)
      pickup_started_ms = async_result_completed_ms(pending, result)

      {revision, data} =
        case owned_revision(data) do
          {:ok, revision, data} -> {{:ok, revision}, data}
          {:error, _} = error -> {error, forget(data)}
        end

      if revision_has_terminal?(revision, pending.tool_call_id) do
        cancel_async_visible_reply(data, pending)
        data = delete_pending_async_tool(data, ref)

        if completion_activates?(pending), do: request_process(data), else: data
      else
        retired_pending = retire_dependency_identity(pending)

        # Archive boundary 5, async arm. Emitted on the settlement path (the
        # already-terminal branch above is a duplicate delivery, not a new
        # result), so a session using async tools has the same complete
        # boundary-5 record as one that does not.
        SalixAgent.EventArchive.Emit.async_tool_result(
          data.agent_id,
          retired_pending[:session_id],
          retired_pending,
          result
        )

        # The pickup ends here, after the archive emit, so the commit fact
        # that follows starts where this one stops.
        emit_async_phase(:async_pickup, data, retired_pending, revision, pickup_started_ms)
        stage_async_tool_terminal(data, ref, retired_pending, result, revision)
      end
    end)
  end

  defp stage_async_tool_terminal(data, ref, pending, result, revision) do
    data
    |> delete_pending_async_tool(ref)
    |> retain_async_tool_terminal(ref, pending, result)
    |> commit_async_tool_result(ref, pending, result, revision)
  end

  defp revision_has_terminal?({:ok, %{state: session}}, tool_call_id),
    do: terminal_async_call?(session, tool_call_id)

  defp revision_has_terminal?(_revision, _tool_call_id), do: false

  defp retire_dependency_identity(pending) when is_map(pending) do
    Map.drop(pending, [:dependency_job, :ref, :pid])
  end

  defp retain_async_tool_terminal(data, ref, pending, result) do
    commit = %{pending: retire_dependency_identity(pending), result: result}

    %{
      data
      | pending_async_tool_commits: Map.put(data.pending_async_tool_commits, ref, commit)
    }
  end

  defp commit_async_tool_result(data, ref, pending, result, revision) do
    link =
      SystemsObservability.Trace.link_from(
        pending[:observability_link] || %{},
        %{:"async.kind" => "tool_completion", surface: "salix"}
      )

    SystemsObservability.Trace.with_span(
      :background_job,
      %{:"job.kind" => "tool_completion", component: "salix_agent", surface: "salix"},
      fn -> do_commit_async_tool_result(data, ref, pending, result, 0, revision) end,
      links: [link]
    )
  end

  # A failed commit must NOT drop the pending result — it is the only copy
  # of the terminal outcome, and an ambiguous/indeterminate storage error
  # says nothing about durability. The completion event is idempotent by
  # tool_call_id (a duplicate terminal apply is a no-op), so retrying the
  # commit is always safe; the result is only surrendered after the whole
  # retry budget is spent.
  @async_commit_retry_ms 1_000
  @async_commit_retry_budget 60

  defp do_commit_async_tool_result(data, ref, pending, result, attempts, revision \\ nil) do
    # A stale retry must never race a terminal that already committed: if the
    # call settled while this result was waiting to be retried, re-committing
    # would enqueue a second notification beside the durable terminal.
    case normalize_async_commit_revision(data, pending, revision) do
      {:ok, %{state: session} = revision} ->
        if terminal_async_call?(session, pending.tool_call_id) do
          Logger.info(
            "internal async tool result dropped: the exact call already has a durable terminal"
          )

          data
          |> retain(revision)
          |> delete_pending_async_tool_commit(ref)
          |> release_failed_prefetch()
          |> request_process()
        else
          attempt_async_tool_commit(data, ref, pending, result, attempts, revision)
        end

      {:error, reason} ->
        retry_async_tool_commit(data, ref, pending, result, attempts, :read, reason)
    end
  end

  defp attempt_async_tool_commit(data, ref, pending, result, attempts, revision) do
    commit_started_ms = SalixAgent.PhaseTelemetry.now_ms()

    case SessionToolExecution.prepare_internal_async_commit(
           data.agent_id,
           pending.session_id,
           pending,
           result,
           revision.state
         ) do
      {:ok, events, observed_result, workspace_commit} ->
        {events, continue?, speculate?} =
          SalixVerifiedKernel.AgentLoop.completion_wake(
            completion_owner(pending),
            sibling_completion_owners(data, ref),
            events,
            InternalSession.query(revision.state, :waiting?)
          )

        data = invalidate_round_config_after(data, result)

        prerequisite =
          if workspace_commit do
            fn ->
              SalixAgent.WorkspaceEvents.commit_prepared_result(
                data.agent_id,
                pending.session_id,
                workspace_commit
              )
            end
          end

        case commit_async_with_prefetch(data, speculate?, pending, revision, events, prerequisite) do
          {:ok, committed_revision, data} ->
            log_repeated_background_results(data, pending, committed_revision)

            config_started_ms =
              emit_async_phase(:async_commit, data, pending, revision, commit_started_ms)

            emit_async_phase(:async_config, data, pending, revision, config_started_ms)

            SessionToolExecution.emit_async(data.agent_id, pending, observed_result)
            cancel_async_visible_reply(data, pending)
            data = data |> retain(committed_revision) |> delete_pending_async_tool_commit(ref)
            notify_session_updated(data)

            if continue?,
              do: continue_after_async_settlement(data, committed_revision),
              else: data

          {:error, reason, data} ->
            retry_async_tool_commit(data, ref, pending, result, attempts, :commit, reason)
        end

      {:error, reason} ->
        retry_async_tool_commit(data, ref, pending, result, attempts, :staging, reason)
    end
  end

  # Keep the owner in this callback while the snapshot and provider run in
  # parallel. Other mailbox entries cannot write through the in-flight CAS.
  # The provider gate also retains fast responses until persistence settles.
  #
  # Speculation only starts when no sibling settlement is close: no other
  # process-local tool of this actor still running or retained for retry,
  # and no work queued in the mailbox (`work_queued?/0`). Such a completion
  # would land while the provider computes, making the speculative response
  # stale before it can apply. The ordinary settlement path defers its activation the same way,
  # so one activation observes every result that has already arrived.
  #
  # A blocked session (a provider call or compaction in flight, or a session
  # retry timer pending) never speculates: the retry fence decides when the
  # next round may start, and settlement only persists the result.
  defp commit_async_with_prefetch(data, speculate?, pending, revision, events, prerequisite) do
    data = take_scheduled_process(data)

    with false <- process_blocked?(data),
         true <- speculate?,
         false <- work_queued?(),
         {:ok, written} <- InternalSessionStore.write_revision(revision, events) do
      prefetch_or_commit(data, pending, revision, written, events, prerequisite)
    else
      _ -> commit_without_prefetch(data, pending, revision, events, prerequisite)
    end
  end

  # The overlapped activation after an async result: the kernel's session
  # driver activates the written result on the fast path, and the result
  # events and the activation commit in one frozen CAS while the round
  # prepares and authorizes the provider. A round that did not start runs
  # again from the durable activation. Any other activation commits the
  # result alone. The answer carries the revision the owner retains.
  defp prefetch_or_commit(data, pending, revision, written, events, prerequisite) do
    fields = %{events: events, prerequisite: prerequisite}
    data = %{data | activation_started_ms: SalixAgent.PhaseTelemetry.now_ms()}

    case data |> driven(written, :prefetch, fields) |> run(:activate_fast) do
      {{:activation_error, reason}, %{gate: gate} = ctx, _driver}
      when SystemsRuntime.Proc.is_ref(gate) ->
        {:error, reason, ctx.data}

      {{ended, _}, ctx, _driver} when ended in [:fast_end, :activation_error] ->
        commit_without_prefetch(ctx.data, pending, revision, events, prerequisite)

      step ->
        data = conclude(step)
        {:ok, data.revision, data}
    end
  end

  # Staging already committed the result's skill events. A snapshot built or
  # refreshed before that commit describes the old catalog, so the next round
  # (speculative or ordinary) rebuilds its configuration after the commit.
  defp invalidate_round_config_after(data, result) do
    if SalixAgent.WorkspaceEvents.runtime_configuration_neutral_result?(result) do
      data
    else
      SalixAgent.RoundConfigPrewarm.discard(data.agent_id)
      SalixAgent.ExternalToolConfigCache.discard(data.agent_id)

      %{
        data
        | round_config_cache: SalixAgent.RoundConfigCache.invalidate(data.round_config_cache)
      }
    end
  end

  defp commit_without_prefetch(data, pending, revision, events, prerequisite) do
    case commit_session_revision(
           data.agent_id,
           pending.session_id,
           revision,
           events,
           prerequisite
         ) do
      {:ok, committed} -> {:ok, committed, release_failed_prefetch(data)}
      {:error, reason} -> {:error, reason, data}
    end
  end

  # A scheduled wake is a coalesced hint for the work this callback is about
  # to process. Consume at most that one hint; keep real mailbox work ordered.
  defp take_scheduled_process(%{process_scheduled: true} = data) do
    SystemsRuntime.Proc.receive do
      :process -> %{data | process_scheduled: false, wake_pending: true}
    after
      0 -> data
    end
  end

  defp take_scheduled_process(data), do: data

  # Facts for the kernel's completion_wake decision: the completion owner of
  # every other process-local call still running, or retained for a commit
  # retry. `ref` excludes the settling result's own retained commit.
  defp sibling_completion_owners(data, ref) do
    Enum.map(data.pending_async_tools, fn {_ref, pending} -> completion_owner(pending) end) ++
      for {commit_ref, commit} <- data.pending_async_tool_commits,
          commit_ref != ref,
          do: completion_owner(commit.pending)
  end

  defp completion_owner(pending) when is_map(pending),
    do: pending[:completion_owner] || pending["completion_owner"]

  defp completion_owner(_pending), do: nil

  # The speculative provider call stayed behind a fence that never opened.
  # Cancel it instead of parking the session behind an obsolete response: the
  # dependency job releases its admission, and a result that already reached
  # the mailbox no longer matches any pending dependency.
  defp release_failed_prefetch(%{pending_llm: %{persistence_gate: gate, pid: pid} = llm} = data) do
    SystemsRuntime.Proc.send(pid, {:persistence_fence, gate, false})
    :ok = DependencyJob.cancel(llm.dependency_job)
    %{data | pending_llm: nil}
  end

  defp release_failed_prefetch(data), do: data

  # Phase facts for the background-result settlement path — the stretch
  # between a background tool finishing and the continuation's activation
  # that the Activity tab otherwise shows as unknown: `async_pickup` (the
  # tool's completion instant → the session revision read), `async_commit`
  # (staging the result, the workspace commit, the session CAS) and
  # `async_config` (waiting for the parallel round-config build past the
  # commit). Stamped on the round that started the tool (its trace context)
  # and keyed by the session's current activation, like Round's own facts;
  # the fact's identity also carries the tool call id, because a round that
  # ran several background tools settles each one separately and readers
  # converge facts on their key. Best-effort like every phase fact; returns
  # the end instant so the next phase starts where this one ended.
  defp emit_async_phase(phase, data, pending, revision, started_ms) do
    ended_ms = SalixAgent.PhaseTelemetry.now_ms()

    _ =
      SalixAgent.PhaseTelemetry.emit(
        phase,
        async_phase_meter_ctx(data, pending),
        async_phase_activation_key(revision),
        started_ms,
        ended_ms
      )

    ended_ms
  end

  defp async_phase_meter_ctx(data, pending) do
    trace = pfield(pending, :trace_ctx) || %{}
    billing = pfield(pending, :billing_context) || %{}

    %{
      agent_id: data.agent_id,
      salix_agent_id: data.agent_id,
      session_id: pfield(pending, :session_id) || data.session_id,
      tenant_id: pfield(pending, :tenant_id) || pfield(billing, :tenant_id),
      group_id: pfield(pending, :group_id) || pfield(billing, :group_id),
      round_id: pfield(trace, :round_id),
      trace_id: pfield(trace, :trace_id),
      request_id: pfield(trace, :request_id),
      billing_context: billing,
      actor_type: pfield(pending, :actor_type) || "tool",
      source_scope: pfield(pending, :tool_call_id)
    }
  end

  defp async_phase_activation_key({:ok, revision}), do: async_phase_activation_key(revision)

  defp async_phase_activation_key(%{state: session})
       when InternalSession.is_session(session),
       do: InternalSession.current_activation_key(session)

  defp async_phase_activation_key(_other), do: nil

  # The instant the background tool finished: its recorded start plus the
  # duration it measured. Without both, the pickup starts at the read.
  defp async_result_completed_ms(pending, result) do
    with started when is_integer(started) <- pfield(pending, :started_at),
         duration when is_integer(duration) and duration >= 0 <- pfield(result, :duration_ms) do
      started + duration
    else
      _ -> SalixAgent.PhaseTelemetry.now_ms()
    end
  end

  defp pfield(map, key) when is_map(map), do: Map.get(map, key) || Map.get(map, to_string(key))
  defp pfield(_other, _key), do: nil

  defp normalize_async_commit_revision(_data, _pending, {:ok, revision}), do: {:ok, revision}

  defp normalize_async_commit_revision(data, pending, nil),
    do: InternalSessionStore.read_revision(data.agent_id, pending.session_id)

  defp normalize_async_commit_revision(_data, _pending, {:error, _} = error), do: error

  # A background tool answered the same way once too often, or its round
  # used up the input's round budget. The owner next handles any eligible
  # runtime failure reply before parking model continuation; the activation
  # planner then idles through the loop's own wakes until fresh input.
  defp log_repeated_background_results(data, pending, %{state: session})
       when InternalSession.is_session(session) do
    cond do
      InternalSession.repeated_tool_results_exhausted?(session) ->
        tool = InternalSession.repeated_tool_result_tool(session)
        streak = InternalSession.consecutive_repeated_tool_results(session)

        Logger.error(
          "internal session #{data.agent_id}/#{pending.session_id} received an identical " <>
            "background result from #{tool} in #{streak} model rounds in a row; ending model continuation"
        )

        CommaLog.log("session_repeated_tool_result_parked", %{
          agent_id: data.agent_id,
          session_id: pending.session_id,
          tool_name: tool,
          consecutive_repeated_tool_results: streak
        })

      InternalSession.input_round_budget_exhausted?(session) ->
        rounds = InternalSession.rounds_since_fresh_input(session)

        Logger.error(
          "internal session #{data.agent_id}/#{pending.session_id} used #{rounds} model " <>
            "rounds on one input without fresh input; ending model continuation"
        )

        CommaLog.log("session_input_round_budget_parked", %{
          agent_id: data.agent_id,
          session_id: pending.session_id,
          rounds_since_fresh_input: rounds,
          input_round_cap: SalixAgent.InternalSession.State.input_round_cap()
        })

      true ->
        :ok
    end

    :ok
  end

  defp log_repeated_background_results(_data, _pending, _revision), do: :ok

  defp retry_async_tool_commit(data, ref, pending, result, attempts, stage, reason) do
    # The durable outcome of the failed step is unknown; the retry reads.
    data = forget(data)

    if attempts + 1 <= @async_commit_retry_budget do
      Logger.warning(
        "internal async tool result #{stage} failed (attempt #{attempts + 1}); " <>
          "retaining the terminal result for retry: #{inspect(reason)}"
      )

      SystemsClock.send_after(
        SystemsRuntime.Proc.self(),
        {:retry_async_tool_commit, ref, pending, result, attempts + 1},
        @async_commit_retry_ms
      )

      data
    else
      Logger.error(
        "internal async tool result #{stage} exhausted its retry budget; " <>
          "terminal result lost: #{inspect(reason)}"
      )

      delete_pending_async_tool_commit(data, ref)
    end
  end

  defp continue_after_async_settlement(
         %{
           pending_llm: pending_llm,
           session_retry_timer: session_retry_timer,
           admission_retry_timer: admission_retry_timer
         } = data,
         _revision
       )
       when is_map(pending_llm) or
              not is_nil(session_retry_timer) or not is_nil(admission_retry_timer),
       do: request_process(data)

  # The overlapped activation left no revision to continue from.
  defp continue_after_async_settlement(data, nil), do: request_process(data)

  defp continue_after_async_settlement(data, committed_revision) do
    if work_queued?() do
      request_process(data)
    else
      data
      |> Map.put(:wake_pending, false)
      |> Map.put(:activation_started_ms, SalixAgent.PhaseTelemetry.now_ms())
      |> process_session(committed_revision)
    end
  end

  # Mailbox entries that a settlement's next activation must observe. The
  # root Server's lease keep-alive probes `busy?/2` on its own schedule, and
  # `:sys.get_state/2` reads the state: neither changes what an activation
  # sees, so one that arrives while a settlement runs does not change the
  # path that settlement takes.
  defp work_queued? do
    case SystemsRuntime.Proc.info(SystemsRuntime.Proc.self(), :message_queue_len) do
      {:message_queue_len, 0} ->
        false

      {:message_queue_len, _queued} ->
        {:messages, messages} = SystemsRuntime.Proc.info(SystemsRuntime.Proc.self(), :messages)
        not Enum.all?(messages, &observation?/1)

      nil ->
        true
    end
  end

  defp observation?({:"$gen_call", _from, :busy?}), do: true
  defp observation?({:system, _from, :get_state}), do: true

  defp observation?({:"$gen_call", _from, {:"$systems_runtime_system", :get_state}}),
    do: true

  defp observation?(_message), do: false

  # A completion whose batch sibling is still settling in this actor is
  # queued without a wake unless the session is idle in a wait: a response
  # computed meanwhile is not steered by a result that lands during it, and
  # the last sibling's completion wakes and materializes every queued result.
  # An idle session in a wait has no response to protect, so each completion
  # wakes it when it settles. The flag is durable, so a stale actor wake
  # cannot bypass it.
  defp commit_session_revision(
         agent_id,
         session_id,
         revision,
         events,
         prerequisite
       ) do
    with {:ok, committed_revision} <-
           InternalSessionStore.commit_revision(
             agent_id,
             session_id,
             revision,
             events,
             [hwm: async_completion_hwm(events), on_conflict: :error],
             prerequisite
           ) do
      {:ok, committed_revision}
    end
  end

  defp commit_revision_events(agent_id, session_id, revision, events) do
    with {:ok, committed} <-
           InternalSessionStore.commit_revision(agent_id, session_id, revision, events,
             hwm: async_completion_hwm(events)
           ) do
      {:ok, committed}
    end
  end

  defp commit_session_events(agent_id, session_id, events) do
    with {:ok, session} <-
           InternalSessionStore.commit(agent_id, session_id, events,
             hwm: async_completion_hwm(events)
           ) do
      {:ok, session}
    end
  end

  defp live_process_tool_call_ids(pending_async_tools, pending_commits)
       when is_map(pending_async_tools) and is_map(pending_commits) do
    commit_pending = Enum.map(Map.values(pending_commits), & &1.pending)

    (Map.values(pending_async_tools) ++ commit_pending)
    |> Enum.map(&(&1[:tool_call_id] || &1["tool_call_id"]))
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
  end

  defp live_process_tool_call_ids(_pending_async_tools, _pending_commits), do: []

  defp async_completion_hwm(events) do
    events
    |> Enum.map(fn event -> event["message_id"] || event[:message_id] || 0 end)
    |> Enum.max(fn -> 0 end)
  end

  defp async_tool_call_progress_event(session_id, tool_call_id, progress) do
    %{
      "type" => "async_tool_call_progress",
      "session_id" => session_id,
      "tool_call_id" => tool_call_id,
      "progress" => progress,
      "updated_at" => SystemsClock.system_time(:millisecond)
    }
  end

  defp terminal_async_status?(status), do: status in ["completed", "failed", "cancelled"]

  defp terminal_async_call?(session, tool_call_id) do
    case InternalSession.lookup_async_call(session, tool_call_id) do
      {:ok, %{"status" => status}} -> terminal_async_status?(status)
      {:archived, _seq} -> true
      _other -> false
    end
  end

  defp runtime_context(data) do
    context = %{
      agent_id: data.agent_id,
      session_id: data.session_id,
      session_actor_pid: SystemsRuntime.Proc.self()
    }

    case data.revision do
      %Revision{} = revision -> Map.put(context, :revision, revision)
      nil -> context
    end
  end

  # ---- the owner's resident revision ----
  #
  # This actor is the only writer of its session (the store refuses any other
  # process), so the revision it last read or committed IS the session until
  # its next commit. Processing entries start from it, every commit hands the
  # next one back, and the store is read only when there is none: at actor
  # start, after a path that wrote through the plain store API, or after a
  # failure whose durable outcome is unknown. A foreign write (an ownership
  # transfer) surfaces as a CAS conflict, and the conflict forgets.

  defp owned_revision(%{revision: %Revision{} = revision} = data), do: {:ok, revision, data}

  defp owned_revision(data) do
    case InternalSessionStore.read_revision(data.agent_id, data.session_id) do
      {:ok, revision} -> {:ok, revision, %{data | revision: revision}}
      {:error, _} = error -> error
    end
  end

  # A Session an external runtime alone fed has its row but no state yet: a
  # tool call that names Session state (its call record, a wait) is its
  # first write.
  defp owned_or_born_revision(data) do
    case owned_revision(data) do
      {:error, :not_found} ->
        with {:ok, revision} <-
               InternalSessionStore.read_or_new_revision(data.agent_id, data.session_id),
             do: {:ok, revision, data}

      result ->
        result
    end
  end

  defp retain(data, %Revision{} = revision), do: mark_durable(%{data | revision: revision})
  defp retain(data, %{revision: %Revision{} = revision}), do: %{data | revision: revision}
  defp retain(data, _without_revision), do: forget(data)

  defp forget(data), do: %{data | revision: nil}

  # A retained revision came from the internal store; publish that once so
  # a delivery facade can route to this session without a store probe.
  defp mark_durable(%{durable_marked: true} = data), do: data

  defp mark_durable(data) do
    _ =
      SystemsRuntime.Registry.update_value(
        SalixAgent.Registry,
        key(data.agent_id, data.session_id),
        fn
          value when is_map(value) -> Map.put(value, :durable, true)
          _other -> %{durable: true}
        end
      )

    %{data | durable_marked: true}
  rescue
    ArgumentError -> data
  end

  defp retain_round_result(data, {:ok, context, _outcome}), do: retain(data, context)
  defp retain_round_result(data, _result), do: forget(data)

  defp with_owned_revision(context, %{revision: %Revision{} = revision}),
    do: Map.put(context, :revision, revision)

  defp with_owned_revision(context, _data), do: Map.delete(context, :revision)

  # A duplicate terminal event must stay a no-op wherever the terminal
  # result lives: the legacy in-map entry (format 1), the window result
  # record, the live-reference pointer, or the archive.
  defp completion_target(session, tool_call_id),
    do: InternalSession.query(session, :completion_target, tool_call_id)

  defp retire_repaired_async_tool_owners(data, %Revision{state: session}) do
    ids =
      Enum.map(data.pending_async_tools, fn {_ref, pending} -> pending.tool_call_id end) ++
        Enum.flat_map(data.pending_async_tool_commits, fn
          {_ref, %{pending: pending}} -> [pending[:tool_call_id] || pending["tool_call_id"]]
          {_ref, %{"pending" => pending}} -> [pending[:tool_call_id] || pending["tool_call_id"]]
          _ -> []
        end)

    Enum.reduce(Enum.uniq(ids), data, fn id, acc ->
      case InternalSession.lookup_async_call(session, id) do
        {:ok, %{"status" => status}} when status in ["completed", "failed", "cancelled"] ->
          retire_terminal_async_tool_owners(acc, id)

        {:archived, _} ->
          retire_terminal_async_tool_owners(acc, id)

        _ ->
          acc
      end
    end)
  end

  defp retire_repaired_async_tool_owners(data, _revision), do: data

  defp async_tool_cancelled?(nil, _pending), do: false

  defp async_tool_cancelled?(session, pending) do
    match?(
      {:ok, %{"status" => "cancelled"}},
      InternalSession.lookup_async_call(session, pending.tool_call_id)
    )
  end

  # The session the round just left behind says which pending background
  # calls it cancelled. A caller without that revision reads once, not once
  # per pending call.
  defp stop_cancelled_pending_async_tools(data, context) do
    if map_size(data.pending_async_tools) == 0 do
      data
    else
      session = context_session(context) || read_session_or_nil(data)

      Enum.reduce(data.pending_async_tools, data, fn {ref, pending}, acc ->
        if async_tool_cancelled?(session, pending) do
          SystemsRuntime.Proc.demonitor(ref, [:flush])
          stop_pending_task(pending)
          cancel_async_visible_reply(data, pending)
          %{acc | pending_async_tools: Map.delete(acc.pending_async_tools, ref)}
        else
          acc
        end
      end)
    end
  end

  defp context_session(%{revision: %Revision{state: session}}), do: session
  defp context_session(_context), do: nil

  defp read_session_or_nil(data) do
    case InternalSessionStore.read(data.agent_id, data.session_id) do
      {:ok, session} -> session
      _ -> nil
    end
  end

  # Modeled in tla/salix/InternalToolCompletionOwner.tla. A durable callback
  # terminal and revocation of every matching process-local producer are one
  # actor-owned transition. Once this turn returns, queued result, timeout,
  # down, and retained-retry messages are stale even after the hot terminal
  # pointer is later retired by compaction/archive.
  defp retire_terminal_async_tool_owners(data, tool_call_id) do
    pending_async_tools =
      Enum.reduce(data.pending_async_tools, data.pending_async_tools, fn {ref, pending}, acc ->
        if exact_async_tool_owner?(pending, data.session_id, tool_call_id) do
          if SystemsRuntime.Proc.is_ref(ref), do: SystemsRuntime.Proc.demonitor(ref, [:flush])
          stop_pending_task(pending)
          Map.delete(acc, ref)
        else
          acc
        end
      end)

    pending_async_tool_commits =
      Enum.reduce(
        data.pending_async_tool_commits,
        data.pending_async_tool_commits,
        fn
          {ref, %{pending: pending}}, acc ->
            if exact_async_tool_owner?(pending, data.session_id, tool_call_id),
              do: Map.delete(acc, ref),
              else: acc

          {ref, %{"pending" => pending}}, acc ->
            if exact_async_tool_owner?(pending, data.session_id, tool_call_id),
              do: Map.delete(acc, ref),
              else: acc

          _entry, acc ->
            acc
        end
      )

    %{
      data
      | pending_async_tools: pending_async_tools,
        pending_async_tool_commits: pending_async_tool_commits
    }
  end

  defp exact_async_tool_owner?(pending, session_id, tool_call_id) when is_map(pending) do
    SalixVerifiedKernel.AgentLoop.terminal_owner(
      pending[:session_id] || pending["session_id"],
      pending[:tool_call_id] || pending["tool_call_id"],
      session_id,
      tool_call_id
    )
  end

  defp exact_async_tool_owner?(_pending, _session_id, _tool_call_id), do: false

  defp cancel_async_visible_reply(data, pending) do
    case pending[:visible_reply_scope] || pending["visible_reply_scope"] do
      %{} = scope -> VisibleReply.cancel(data.agent_id, pending.session_id, scope)
      _ -> :ok
    end
  end

  defp stop_pending_task(%{dependency_job: %DependencyJob{} = job}) do
    DependencyJob.cancel(job)
  end

  defp stop_pending_task(%{pid: pid}) when SystemsRuntime.Proc.is_process(pid) do
    if SystemsRuntime.Proc.alive?(pid), do: SystemsRuntime.Proc.exit(pid, :kill)
    :ok
  end

  defp stop_pending_task(_pending), do: :ok

  defp delete_pending_async_tool(data, ref) do
    %{data | pending_async_tools: Map.delete(data.pending_async_tools, ref)}
  end

  defp delete_pending_async_tool_commit(data, ref) do
    %{
      data
      | pending_async_tool_commits: Map.delete(data.pending_async_tool_commits, ref)
    }
  end

  # A direct Session-tool caller owns progress and terminal observation by
  # polling the exact durable tool_call_id. Starting, completing, cancelling,
  # or handing off that call must not become an unrelated model/repair wake.
  # Round-owned tools retain the normal wake path.
  # The kernel's completion_wake decision for one call with no siblings.
  defp completion_activates?(pending) do
    {_events, activates?, _speculate?} =
      SalixVerifiedKernel.AgentLoop.completion_wake(completion_owner(pending), [], [], false)

    activates?
  end

  defp notify_session_updated(data) do
    SalixAgent.Notifier.notify(data.agent_id, {:session_updated, data.session_id})
    SessionActivity.notify(data.agent_id, data.session_id)
    :ok
  end

  defp inbound_payload(%{payload: payload}) when is_map(payload), do: payload
  defp inbound_payload(%{"payload" => payload}) when is_map(payload), do: payload
  defp inbound_payload(_entry), do: %{}

  defp inbound_source_message_id(%{source_message_id: source}), do: source
  defp inbound_source_message_id(%{"source_message_id" => source}), do: source
  defp inbound_source_message_id(_entry), do: nil

  # A Session update that names `handover_cold_cache` sets the Session's own
  # cold-cache choice (`nil` clears it to the Group default).
  defp put_handover_choice(update, payload) do
    cond do
      Map.has_key?(payload, :handover_cold_cache) ->
        Map.put(update, "handover_cold_cache", payload[:handover_cold_cache])

      Map.has_key?(payload, "handover_cold_cache") ->
        Map.put(update, "handover_cold_cache", payload["handover_cold_cache"])

      true ->
        update
    end
  end

  # A handover control names its mode: `"clear"` or the default `"afresh"`.
  defp control_mode(%{payload: %{} = payload}), do: payload[:mode] || payload["mode"]
  defp control_mode(%{"payload" => %{} = payload}), do: payload[:mode] || payload["mode"]
  defp control_mode(_entry), do: nil

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), stringify(v)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value

  # One tool call in this Session (`execute_tool/5`),
  # over the owner's resident revision: the tool reads it as its context and
  # its events commit on it.
  defp execute_tool_call(tool_name, attrs, source_message_ids, data) do
    with {:ok, revision, data} <- owned_revision(data) do
      case SessionToolExecution.execute(
             data.agent_id,
             data.session_id,
             :internal,
             source_message_ids,
             tool_name,
             attrs,
             revision.state
           ) do
        {:ok, result, pending_async, events, observed_result} ->
          case commit_tool_events(data, revision, events) do
            {:ok, data} ->
              SessionToolExecution.emit_result(observed_result)

              data =
                Enum.reduce(pending_async, data, fn item, acc ->
                  %{acc | pending_async_tools: Map.put(acc.pending_async_tools, item.ref, item)}
                end)

              data =
                if Enum.any?(pending_async, &completion_activates?/1) do
                  request_process(data)
                else
                  data
                end

              reply({:ok, result}, data)

            {:error, reason, data} ->
              reply({:error, reason}, data)
          end

        # The tool may have written this Session before it failed.
        {:error, _} = error ->
          reply(error, forget(data))
      end
    else
      {:error, _} = error -> reply(error, forget(data))
    end
  end

  defp commit_tool_events(data, revision, events) do
    case commit_revision_events(data.agent_id, data.session_id, revision, events) do
      {:ok, committed} ->
        {:ok, retain(data, committed)}

      # The tool wrote this Session through the plain store API (a direct
      # capability admission) after this revision: its events commit on the
      # stored one.
      {:error, {:stale_revision, _}} ->
        case commit_session_events(data.agent_id, data.session_id, events) do
          {:ok, _session} -> {:ok, forget(data)}
          {:error, reason} -> {:error, reason, forget(data)}
        end

      {:error, reason} ->
        {:error, reason, forget(data)}
    end
  end
end
