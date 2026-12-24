defmodule SalixAgent.AgentActor.SessionDelivery do
  require SystemsRuntime.Proc

  @moduledoc false

  alias SalixAgent.{
    InternalSessionFleet,
    InternalSessionStore
  }

  @type wake_target :: %{runtime: :internal, session_id: String.t()}
  @type result ::
          {:ok, :committed, [wake_target()]}
          | {:ok, :duplicate}
          | {:ok, :ignored}
          | {:error, term()}

  @spec validate_payload(map()) :: :ok | {:error, :missing_session_id | :invalid_session_id}
  def validate_payload(payload) when is_map(payload) do
    case require_session_id(payload) do
      {:ok, _session_id} -> :ok
      {:error, _} = error -> error
    end
  end

  # Pure session lifecycle frames never reach a CMFT station. Everything else a
  # Router or Worker is offered (user and attachment-only messages, cron,
  # heartbeat, proactive, meeting `session_log`, Task callbacks, system and
  # internal notices) is offered to the CMFT inbound dispatcher, which decides by
  # the Swarm's mode. `wait_timeout` is the cloud runtime's own `wait_for` timer:
  # a CMFT-handled Session never armed one.
  @cmft_control_kinds MapSet.new([
                        "session_create",
                        "session_update",
                        "session_fork",
                        "session_compact",
                        "wait_timeout"
                      ])

  @spec stage(String.t(), map(), keyword()) :: result()
  def stage(agent_id, entry, opts \\ []) do
    # Archive boundary 1, at STAGE time — so deliveries later deduped, dropped
    # or dead-lettered are still captured; the loop's inbound surface is what
    # was OFFERED to it, not only what it acted on.
    #
    # This wrapper exists so the emitter cannot be bypassed. It used to live in
    # the catch-all `do_stage/3` clause, which meant every kind-matched clause
    # ahead of it — session_create/update/fork/compact/log and wait_timeout —
    # archived nothing. session_log in particular is content-bearing: it is how
    # meeting runtime events enter a session.
    SalixAgent.EventArchive.Emit.delivery(agent_id, entry)

    started = SystemsClock.monotonic_time(:millisecond)

    case maybe_intercept_cmft(agent_id, entry, opts) do
      :passthrough ->
        do_stage(agent_id, entry, opts)

      {:cmft_forward, forward_fun} when is_function(forward_fun, 0) ->
        cmft_timing(:cmft_prepare, agent_id, entry, started, :ok)
        cmft_forward(agent_id, entry, opts, forward_fun)

      :cmft_frontier ->
        cmft_frontier(agent_id, entry, opts)

      {:handled, result} ->
        result

      {:error, _reason} = error ->
        error
    end
  end

  # An input a CMFT machine takes never enters the Session's actor or state:
  # the store keeps only its dedupe row (with its provenance) and the
  # Conversation frontier it moves (`InternalSessionStore.PG`). A pending
  # row keeps its provenance before the frame leaves, so a tool call the
  # frame's token makes finds the input's origin at once; the dedupe row is
  # written only after the machine's ack, so a frame that does not leave is
  # no duplicate and its retry (on CMFT or in the cloud) stages it again. A retired Session
  # refuses it, and an accepted one is answered as a duplicate without
  # reaching the machine.
  defp cmft_forward(agent_id, entry, opts, forward_fun) do
    with {:ok, session_id, epoch} <- cmft_admission(agent_id, entry, opts) do
      case InternalSessionStore.prepare_external_delivery(agent_id, session_id, entry, epoch) do
        {:ok, :prepared} -> do_cmft_forward(agent_id, session_id, epoch, entry, forward_fun)
        {:ok, :duplicate} -> commit_cmft_input(agent_id, session_id, epoch, entry)
        {:error, reason} -> cmft_store_error(reason)
      end
    end
  end

  # A Conversation message the CMFT-run Session is not the target of: only
  # its frontier moves.
  defp cmft_frontier(agent_id, entry, opts) do
    with {:ok, session_id, epoch} <- cmft_admission(agent_id, entry, opts),
         do: commit_cmft_input(agent_id, session_id, epoch, entry)
  end

  # The fences the Session's owner applies to a delivery: the agent is not
  # stopped, a Router delivery names the Router's canonical Session, and the
  # store writes only at the owner epoch held when the delivery started (an
  # owner superseded before the machine's ack commits nothing).
  defp cmft_admission(agent_id, entry, opts) do
    with {:ok, session_id} <- require_session_id(entry.payload),
         :ok <- SalixAgent.Control.ensure_not_stopped(agent_id),
         :ok <- admit_router_session(session_id, opts),
         {:ok, epoch} <- owner_epoch(agent_id) do
      {:ok, session_id, epoch}
    end
  end

  # The epoch this node owns the agent at (`SalixAgent.OwnershipCell`, as a
  # Session actor stamps its writes), fixed for the whole delivery. A
  # delivery that reaches an agent whose owner is not running here yet (a
  # cold start) starts it and waits for its claim first, so no claim lands
  # while the frame is out.
  defp owner_epoch(agent_id) do
    case SalixAgent.OwnershipCell.fetch(agent_id) do
      {:ok, epoch} -> {:ok, epoch}
      :fenced -> {:error, :fenced}
      :absent -> InternalSessionFleet.claimed_owner_epoch(agent_id)
    end
  end

  defp admit_router_session(session_id, opts) do
    case Keyword.get(opts, :router_owner) do
      pid when SystemsRuntime.Proc.is_process(pid) ->
        SalixAgent.AgentRoleActor.admit_canonical_session(pid, session_id)

      _other ->
        :ok
    end
  end

  defp do_cmft_forward(agent_id, session_id, epoch, entry, forward_fun) do
    forwarded = SystemsClock.monotonic_time(:millisecond)
    forward = forward_fun.()
    cmft_timing(:cmft_forward, agent_id, entry, forwarded, forward)

    with {:ok, _ack} <- forward do
      committing = SystemsClock.monotonic_time(:millisecond)
      result = commit_cmft_input(agent_id, session_id, epoch, entry)
      cmft_timing(:cmft_commit, agent_id, entry, committing, result)

      if match?({:ok, :committed, _}, result),
        do: note_external_source(agent_id, session_id, entry)

      result
    end
  end

  # The machine took the input: the Session's per-thread status surfaces show
  # its work in this input's thread while the machine's turn runs
  # (`SalixAgent.ExternalTurnSources`). For one redelivery on idle, track human
  # mentions, direct messages and inputs with no mention information.
  defp note_external_source(agent_id, session_id, entry) do
    case Map.get(entry, :source_message_id) do
      source_id when is_binary(source_id) and source_id != "" ->
        origin = entry_trusted_origin(entry)

        SalixAgent.ExternalTurnSources.taken(
          agent_id,
          session_id,
          source_id,
          trusted_origin: origin
        )

        maybe_owe_external_source(agent_id, session_id, source_id, entry, origin)
        SalixAgent.SessionActivity.notify(agent_id, session_id)

      _none ->
        :ok
    end
  end

  defp maybe_owe_external_source(agent_id, session_id, source_id, entry, origin) do
    payload = Map.get(entry, :payload) || Map.get(entry, "payload")

    with true <- is_map(payload),
         true <- user_message_payload?(payload),
         true <- is_map(origin),
         true <- asks_agent?(origin),
         false <- Map.has_key?(origin, "triage_delegation"),
         false <- SalixStore.ActingPerson.group_triage_source_id?(source_id),
         false <- String.contains?(source_id, ":redelivery:"),
         {:ok, redelivery_ref} <- external_redelivery_ref(entry, origin),
         %{} = kernel_entry <- SalixAgent.InternalSession.source_entry(origin, source_id) do
      SalixAgent.ExternalTurnSources.owe(
        agent_id,
        session_id,
        source_id,
        kernel_entry,
        redelivery_ref
      )
    else
      _ -> :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp asks_agent?(%{"provider_context" => %{"bot_mentioned" => mentioned}} = origin)
       when mentioned in [false, "false"],
       do: SalixAgent.Principal.direct_dm_origin?(origin)

  defp asks_agent?(_origin), do: true

  defp user_message_payload?(payload) do
    kind = Map.get(payload, :kind, Map.get(payload, "kind"))
    role = Map.get(payload, :role, Map.get(payload, "role"))
    kind in [nil, "", "user", "message"] and role == "user"
  end

  defp external_redelivery_ref(entry, origin) do
    conv_source = Map.get(entry, :conversation_source) || Map.get(entry, "conversation_source")

    message_id =
      Map.get(entry, :conversation_message_id) || Map.get(entry, "conversation_message_id")

    with true <- is_map(conv_source),
         group_id when is_binary(group_id) and group_id != "" <-
           present_string(conv_source["group_id"] || conv_source[:group_id]) ||
             present_string(origin["agent_group_id"]),
         conversation_id when is_binary(conversation_id) and conversation_id != "" <-
           present_string(conv_source["conversation_id"] || conv_source[:conversation_id]),
         participant_id when is_binary(participant_id) and participant_id != "" <-
           present_string(conv_source["participant_id"] || conv_source[:participant_id]),
         message_id when is_binary(message_id) and message_id != "" <-
           present_string(message_id) do
      {:ok,
       %{
         group_id: group_id,
         conversation_id: conversation_id,
         message_id: message_id,
         participant_id: participant_id
       }}
    else
      _ -> :error
    end
  end

  defp present_string(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp present_string(_value), do: nil

  defp entry_trusted_origin(entry) when is_map(entry) do
    payload = Map.get(entry, :payload) || Map.get(entry, "payload")

    payload_origin =
      if is_map(payload) do
        Map.get(payload, :trusted_origin) || Map.get(payload, "trusted_origin")
      end

    cond do
      is_map(payload_origin) ->
        payload_origin

      is_map(Map.get(entry, :trusted_origin)) ->
        Map.get(entry, :trusted_origin)

      is_map(Map.get(entry, "trusted_origin")) ->
        Map.get(entry, "trusted_origin")

      true ->
        nil
    end
  end

  defp commit_cmft_input(agent_id, session_id, epoch, entry) do
    case InternalSessionStore.commit_external_delivery(agent_id, session_id, entry, epoch) do
      {:ok, status} ->
        # A Session actor that still runs here (the Session ran in the
        # cloud before) reads the frontier it no longer holds.
        SalixAgent.InternalSessionActor.written_elsewhere(agent_id, session_id)
        if status == :committed, do: {:ok, :committed, []}, else: {:ok, :duplicate}

      {:error, reason} ->
        cmft_store_error(reason)
    end
  end

  defp cmft_store_error(:session_read_only), do: {:error, :session_read_only}
  defp cmft_store_error({:fenced, _current} = fenced), do: {:error, fenced}
  defp cmft_store_error(reason), do: {:error, {:unavailable, {:session_probe, reason}}}

  # How long each step of a CMFT delivery takes, from the stage of the input:
  # preparing the frame, the station's ack, and committing the input to the
  # Session (`SalixAgent.DeliveryTelemetry`, phases `cmft_prepare`,
  # `cmft_forward` and `cmft_commit`).
  defp cmft_timing(phase, agent_id, entry, started, result) do
    payload = Map.get(entry, :payload) || %{}

    SalixAgent.DeliveryTelemetry.emit(
      phase,
      cmft_outcome(result),
      SystemsClock.monotonic_time(:millisecond) - started,
      agent_id
      |> SalixAgent.DeliveryTelemetry.identity(
        payload[:session_id] || payload["session_id"],
        Map.get(entry, :source_message_id)
      )
      |> Map.put(:source_sent_at_ms, payload[:source_sent_at_ms] || payload["source_sent_at_ms"])
      |> Map.put(:error_class, cmft_error_class(result)),
      cmft_reason(result)
    )
  end

  defp cmft_outcome(:ok), do: :ok
  defp cmft_outcome({:ok, _}), do: :ok
  defp cmft_outcome({:ok, _, _}), do: :ok
  defp cmft_outcome(_error), do: :error

  defp cmft_reason({:error, :timeout}), do: :timeout
  defp cmft_reason({:error, {:timeout, _}}), do: :timeout
  defp cmft_reason({:error, _}), do: :other
  defp cmft_reason(_ok), do: :none

  # Atom tags only (`SalixAgent.DeliveryTelemetry.error_class/1`), e.g.
  # `saturated` or `unavailable:session_probe`.
  defp cmft_error_class({:error, _} = error), do: SalixAgent.DeliveryTelemetry.error_class(error)
  defp cmft_error_class(_ok), do: nil

  @doc """
  An external runtime's turn ended (CMFT usage report): acknowledges the
  input that arrived before the turn started, which that turn took. Input
  that arrived while it ran stays the current turn for the next one.
  """
  def settle_external_turn(agent_id, session_id, started_at_ms)
      when is_binary(agent_id) and is_binary(session_id) and is_integer(started_at_ms) do
    # Only a Session with transcript or queued input holds a turn to
    # acknowledge (input it took before an external runtime took it over); a
    # Session an external runtime alone fed has none, and no actor starts
    # for it.
    case InternalSessionStore.PG.holds_turn?(agent_id, session_id) do
      {:ok, true} ->
        InternalSessionFleet.ack_external_input(agent_id, session_id, %{before_ms: started_at_ms})

      {:ok, false} ->
        {:ok, :none}

      {:error, _} = error ->
        error
    end
  end

  defp maybe_intercept_cmft(agent_id, entry, opts) when is_map(entry) do
    router_context? =
      SystemsRuntime.Proc.is_process(Keyword.get(opts, :router_owner)) or
        Keyword.get(opts, :cmft_check, false)

    payload = Map.get(entry, :payload)
    kind = is_map(payload) && (payload[:kind] || payload["kind"])

    cond do
      not router_context? ->
        :passthrough

      Map.get(entry, :conversation_scan_only) == true ->
        cmft_scan(agent_id, entry)

      not is_map(payload) ->
        :passthrough

      payload[:no_wake] == true or payload["no_wake"] == true ->
        :passthrough

      payload[:cmft_handled] == true or payload["cmft_handled"] == true ->
        :passthrough

      is_binary(kind) and MapSet.member?(@cmft_control_kinds, kind) ->
        :passthrough

      true ->
        case SystemsRuntime.get_env(:salix_agent, :cmft_inbound_dispatcher) do
          nil ->
            :passthrough

          mod ->
            mod.maybe_dispatch_staged_delivery(agent_id, entry, opts)
        end
    end
  end

  defp maybe_intercept_cmft(_agent_id, _entry, _opts), do: :passthrough

  # A frontier-only advance of a Session its Swarm's CMFT machine runs moves
  # the frontier there too, so the Session's actor never starts for it.
  defp cmft_scan(agent_id, %{payload: payload}) when is_map(payload) do
    mod = SystemsRuntime.get_env(:salix_agent, :cmft_inbound_dispatcher)
    session_id = payload[:session_id] || payload["session_id"]

    with true <- is_atom(mod) and not is_nil(mod) and is_binary(session_id),
         true <- Code.ensure_loaded?(mod) and function_exported?(mod, :runs_on_cmft?, 2) do
      case mod.runs_on_cmft?(agent_id, session_id) do
        true -> :cmft_frontier
        false -> :passthrough
        {:error, _} = error -> error
      end
    else
      false -> :passthrough
    end
  end

  defp cmft_scan(_agent_id, _entry), do: :passthrough

  defp do_stage(agent_id, %{payload: %{kind: "session_create"}} = entry, opts) do
    with {:ok, session_id} <- require_session_id(entry.payload) do
      stage_internal_control(agent_id, session_id, entry, "session_create", opts)
    end
  end

  defp do_stage(agent_id, %{payload: %{kind: "session_update"}} = entry, opts) do
    with {:ok, session_id} <- require_session_id(entry.payload) do
      stage_internal_control(agent_id, session_id, entry, "session_update", opts)
    end
  end

  defp do_stage(agent_id, %{payload: %{kind: "session_fork"}} = entry, opts) do
    with {:ok, session_id} <- require_session_id(entry.payload) do
      stage_internal_control(agent_id, session_id, entry, "session_fork", opts)
    end
  end

  defp do_stage(agent_id, %{payload: %{kind: "session_compact"}} = entry, opts) do
    with {:ok, session_id} <- require_session_id(entry.payload) do
      stage_internal_control(agent_id, session_id, entry, "session_compact", opts)
    end
  end

  defp do_stage(agent_id, %{payload: %{kind: "session_log"}} = entry, opts) do
    with {:ok, session_id} <- require_session_id(entry.payload) do
      stage_internal_control(agent_id, session_id, entry, "session_log", opts)
    end
  end

  defp do_stage(agent_id, %{payload: %{kind: "wait_timeout"}} = entry, opts) do
    with {:ok, session_id} <- require_session_id(entry.payload),
         {:ok, birth} <- session_birth_runtime(agent_id, session_id) do
      # A wait_timeout was armed by a live session, so it should always find
      # its session; the :new fallback only covers a session deleted under an
      # in-flight timer, where the store answers its own not-found.
      case birth do
        :internal -> commit_internal_wait_timeout(agent_id, session_id, entry, opts)
        :retired -> {:ok, :ignored}
        :new -> place_new_session(agent_id, session_id, entry, opts, :wait_timeout)
      end
    end
  end

  # A delivery addressed to an existing session goes to that session. A
  # retired session (`SalixAgent.RetiredSessions`) is read-only. Only a
  # session that exists nowhere is a new-session placement.
  defp do_stage(agent_id, entry, opts) do
    with {:ok, session_id} <- require_session_id(entry.payload) do
      if SystemsRuntime.Proc.is_process(Keyword.get(opts, :router_owner)) do
        # The Router owner fences this exact canonical Session inside
        # InternalSessionFleet.stage_delivery/4. Router Sessions are created
        # with their birth marker, so another storage probe cannot change
        # the routing decision.
        stage_internal_delivery(agent_id, session_id, entry, opts)
      else
        with {:ok, birth} <- session_birth_runtime(agent_id, session_id) do
          case birth do
            :internal -> stage_internal_delivery(agent_id, session_id, entry, opts)
            :retired -> {:error, :session_read_only}
            :new -> place_new_session(agent_id, session_id, entry, opts, :delivery)
          end
        end
      end
    end
  end

  # Birth and first state/input are committed together by the Session Store.
  defp place_new_session(agent_id, session_id, entry, opts, :wait_timeout),
    do: commit_internal_wait_timeout(agent_id, session_id, entry, opts)

  defp place_new_session(agent_id, session_id, entry, opts, :delivery),
    do: stage_internal_delivery(agent_id, session_id, entry, opts)

  @doc false
  def session_birth_runtime(agent_id, session_id) do
    case InternalSessionStore.birth(agent_id, session_id) do
      {:ok, :deleted} -> {:error, :session_read_only}
      {:ok, _} = result -> result
      {:error, reason} -> {:error, {:unavailable, {:session_probe, reason}}}
    end
  end

  defp commit_internal_wait_timeout(agent_id, session_id, entry, opts) do
    case InternalSessionFleet.stage_wait_timeout(agent_id, session_id, entry, opts) do
      {:ok, :committed} -> {:ok, :committed, wake_targets(session_id, entry, :internal)}
      {:ok, :duplicate} -> {:ok, :duplicate}
      {:ok, :ignored} -> {:ok, :ignored}
      {:error, _} = err -> err
    end
  end

  defp stage_internal_delivery(agent_id, session_id, entry, opts) do
    case InternalSessionFleet.stage_delivery(agent_id, session_id, entry, opts) do
      {:ok, :activated} -> {:ok, :committed, []}
      {:ok, :committed} -> {:ok, :committed, wake_targets(session_id, entry, :internal)}
      {:ok, :duplicate} -> {:ok, :duplicate}
      {:error, _} = err -> err
    end
  end

  defp stage_internal_control(agent_id, session_id, entry, control_kind, opts) do
    case require_internal_runtime(agent_id, session_id, control_kind) do
      :ok ->
        case InternalSessionFleet.stage_control(agent_id, session_id, entry, passive_opts(opts)) do
          {:ok, :committed} -> {:ok, :committed, []}
          {:error, _} = err -> err
        end

      :retired ->
        {:ok, :ignored}

      {:error, _} = err ->
        err
    end
  end

  defp passive_opts(opts), do: Keyword.put(opts, :process_on_init, false)

  # Control entries follow the same session-grain authority as deliveries:
  # a control op addressed to a retired session is ignored. Internal control
  # ops CREATE missing sessions (the fleet's ensure_started path), so a
  # creating op claims the birth marker like any other new-session placement.
  defp require_internal_runtime(agent_id, session_id, control_kind) do
    result = session_birth_runtime(agent_id, session_id)

    case result do
      {:ok, kind} when kind in [:internal, :new] ->
        :ok

      {:ok, :retired} ->
        CommaLog.log("absorb_internal_control_ignored", %{
          agent_id: agent_id,
          kind: control_kind,
          runtime: "retired"
        })

        :retired

      {:error, _} = err ->
        err
    end
  end

  defp wake_targets(_session_id, %{conversation_scan_only: true}, _runtime), do: []

  defp wake_targets(session_id, %{payload: payload}, runtime) when runtime == :internal do
    if payload[:no_wake] == true or payload["no_wake"] == true do
      []
    else
      [
        %{
          runtime: runtime,
          session_id: session_id
        }
      ]
    end
  end

  defp require_session_id(payload) when is_map(payload) do
    case payload[:session_id] || payload["session_id"] do
      sid when is_binary(sid) ->
        sid = String.trim(sid)

        cond do
          sid == "" -> {:error, :missing_session_id}
          SalixStore.Ids.valid_session_id?(sid) -> {:ok, sid}
          true -> {:error, :invalid_session_id}
        end

      _ ->
        {:error, :missing_session_id}
    end
  end

  defp require_session_id(_payload), do: {:error, :missing_session_id}
end
