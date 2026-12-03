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

  # An external runtime's current turn: when more than `over` inputs are
  # unacknowledged, all but the newest `keep` are acknowledged.
  @cmft_turn %{keep: 32, over: 64}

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

      {:handled, result} ->
        result

      {:error, _reason} = error ->
        error
    end
  end

  # A delivery the session would refuse or has already taken never reaches
  # the station: an invalid Session id or a retired Session fails as it would
  # in the cloud, and a duplicate is answered by the session's own dedupe.
  defp cmft_forward(agent_id, entry, opts, forward_fun) do
    case cmft_forward_admission(agent_id, entry) do
      :forward -> do_cmft_forward(agent_id, entry, opts, forward_fun)
      :stage -> do_stage(agent_id, entry, opts)
      {:error, _} = error -> error
    end
  end

  defp cmft_forward_admission(agent_id, entry) do
    with {:ok, session_id} <- require_session_id(entry.payload),
         {:ok, birth} <- session_birth_runtime(agent_id, session_id) do
      case birth do
        :retired ->
          {:error, :session_read_only}

        :internal ->
          case cmft_input_committed?(agent_id, session_id, Map.get(entry, :source_message_id)) do
            true -> :stage
            false -> :forward
          end

        _new ->
          :forward
      end
    end
  end

  # The Session's durable input ledger, which outlives the queue: an input
  # the Session absorbed long ago is still a duplicate.
  defp cmft_input_committed?(agent_id, session_id, source_id) when is_binary(source_id) do
    match?({:ok, true}, InternalSessionStore.input_committed?(agent_id, session_id, source_id))
  end

  defp cmft_input_committed?(_agent_id, _session_id, _source_id), do: false

  defp do_cmft_forward(agent_id, entry, opts, forward_fun) do
    # Dispatch to the CMFT station BEFORE committing the session ledger /
    # conversation frontier so station rejection or timeout retries cleanly.
    # On ack, preserve the original user message payload (for trusted_origin,
    # source_message_id, and trusted_attachment_refs provenance) while
    # marking activate_on_admission: false and no_wake: true so the cloud
    # LLM is never woken.
    forwarded = SystemsClock.monotonic_time(:millisecond)
    forward = forward_fun.()
    cmft_timing(:cmft_forward, agent_id, entry, forwarded, forward)

    with {:ok, _ack} <- forward do
      committing = SystemsClock.monotonic_time(:millisecond)

      cmft_entry =
        entry
        |> Map.put(:activate_on_admission, false)
        |> Map.update!(:payload, fn payload ->
          payload
          |> Map.put(:no_wake, true)
          |> Map.put(:cmft_handled, true)
          |> Map.delete(:provider_reply_obligation)
          |> Map.delete("provider_reply_obligation")
        end)

      result = do_stage(agent_id, cmft_entry, Keyword.put(opts, :external_bound, @cmft_turn))

      if match?({:ok, :committed, _}, result) and control_entry?(cmft_entry),
        do: absorb_cmft_input(agent_id, cmft_entry)

      cmft_timing(:cmft_commit, agent_id, entry, committing, result)
      result
    end
  end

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

  # The external runtime's turn starts here: the input becomes transcript
  # (the current turn's trusted origins and visible-reply scope) instead of
  # waiting in the queue for a cloud activation that never comes, and the
  # unacknowledged window stays bounded (`@cmft_turn`). The Session's owner
  # does it in the call that commits a delivery (`external_bound:`). Best
  # effort: a failure leaves the input queued, and the next CMFT delivery
  # absorbs it.

  # A control entry (a meeting `session_log`) commits through the plain
  # control path, which absorbs nothing.
  defp control_entry?(%{payload: payload}),
    do: (payload[:kind] || payload["kind"]) == "session_log"

  defp absorb_cmft_input(agent_id, %{payload: payload}) do
    with {:ok, session_id} <- require_session_id(payload),
         {:ok, _} <- InternalSessionFleet.absorb_external_input(agent_id, session_id) do
      InternalSessionFleet.ack_external_input(agent_id, session_id, @cmft_turn)
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @doc """
  An external runtime's turn ended (CMFT usage report): acknowledges the
  input that arrived before the turn started, which that turn took. Input
  that arrived while it ran stays the current turn for the next one.
  """
  def settle_external_turn(agent_id, session_id, started_at_ms)
      when is_binary(agent_id) and is_binary(session_id) and is_integer(started_at_ms),
      do:
        InternalSessionFleet.ack_external_input(agent_id, session_id, %{before_ms: started_at_ms})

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
        :passthrough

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
