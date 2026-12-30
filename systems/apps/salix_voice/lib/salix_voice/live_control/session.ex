defmodule SalixVoice.LiveControl.Session do
  @moduledoc "One socket owns one lease, one heartbeat and at most one command."
  use SystemsRuntime.Server, restart: :temporary
  alias SystemsRuntime.{Proc, Server}
  alias SalixVoice.LiveControl.HandoffPort
  alias SalixVoice.LiveControl.Protocol, as: P
  require Logger

  @fatal ~w(user_takeover lease_lost screen_locked outcome_unknown)
  @errors @fatal ++
            ~w(secure_input permission_denied capture_failed unsupported_action transport_error invalid_frame bounds model_unavailable)
  @reasons @errors ++ ~w(stale_target geom_changed duplicate_action_id wait_timeout cancelled)
  @raw_reasons @reasons ++
                 ~w(step_failed command_failed command_timeout max_steps too_many_rejections handoff_in_progress unsupported_platform invalid_action model_response)
  @handoff_reasons ~w(complex multi_file history background approval unsafe)
  @aim_actions ~w(click double_click right_click drag scroll type)
  @no_effect_actions ~w(click double_click right_click drag)
  @prefetch_zero Map.new(
                   ~w(obs obs_at obs_hint pending_draft proposal queued_cmd idle_prefetch aim_pid)a,
                   &{&1, nil}
                 )

  def start_link(args), do: Server.start_link(__MODULE__, args)
  def prefetch(pid, draft \\ nil), do: Server.cast(pid, {:prefetch, draft})
  def cancel_command(pid, id \\ nil), do: Server.cast(pid, {:cancel_command, id})
  def command(pid, id, text), do: Server.cast(pid, %{id: id, text: text, received_at: now()})
  def stop(pid), do: Server.cast(pid, :stop)
  @impl true
  def init(s) do
    Proc.trap_exit(true)
    Proc.monitor(s.owner)

    state = %{
      private_ui: s[:private_ui] || s[:standing_memory] not in [nil, []],
      worker: nil,
      timer: nil,
      acting: false,
      acting_action_id: nil,
      pending: nil,
      cancel_current: false,
      deferred_idle: [],
      barrier: %{},
      accepted: MapSet.new(),
      recent_commands: []
    }

    state = Map.merge(state, %{session_id: Proc.uuid(), handoff_task: nil, handed_off: false})
    {:ok, Map.merge(s, Map.merge(state, @prefetch_zero)), {:continue, :open}}
  end

  @impl true
  def format_status(status), do: Map.put(status, :state, :redacted)

  @impl true
  def handle_continue(:open, s) do
    mode = Map.get(s, :ax_mode, "delta")
    opts = %{crop: s.crop, max_width: 1280, watchdog_ms: 5000, ax_mode: mode}

    case s.device.open(Map.delete(s, :standing_memory), opts) do
      {:ok, target} ->
        state = Map.put(s, :target, target)
        start = %{session_id: s.session_id, model: s.model.model_id(s)}
        emit(s, "session.started", Map.put(start, :coord_space, s.model.coord_space(s)))
        status(s, "idle")
        schedule()
        {:noreply, start_observe(state, nil)}

      {:error, r} ->
        lost(s, r)
    end
  end

  @impl true
  def handle_cast(:stop, s), do: {:stop, :normal, s}

  def handle_cast({:cancel_command, nil}, %{timer: nil} = s), do: {:noreply, clear_prefetch(s)}

  def handle_cast({:cancel_command, nil}, %{acting: true} = s) do
    maybe_cancel_act(s)
    deferred = if s.pending, do: [s.pending.id | s.deferred_idle], else: s.deferred_idle
    {:noreply, %{s | pending: nil, cancel_current: true, deferred_idle: deferred}}
  end

  def handle_cast({:cancel_command, nil}, s), do: finish(s, nil, false, nil, nil, s.id)

  def handle_cast({:cancel_command, id}, %{pending: %{id: id}} = s),
    do: {:noreply, %{s | pending: nil, deferred_idle: [id | s.deferred_idle]}}

  def handle_cast({:cancel_command, id}, %{timer: t, id: id, acting: true} = s) when t != nil do
    maybe_cancel_act(s)
    {:noreply, %{s | cancel_current: true}}
  end

  def handle_cast({:cancel_command, id}, %{timer: t, id: id} = s) when t != nil,
    do: finish(s, nil, false, nil, nil, s.id)

  def handle_cast({:cancel_command, _}, s), do: {:noreply, s}

  def handle_cast({:prefetch, _}, s) when s.timer != nil or s.handoff_task != nil,
    do: {:noreply, s}

  def handle_cast({:prefetch, draft}, s) do
    hint = if norm = normalize_draft(draft), do: %{exact_text: String.trim(draft), norm: norm}
    t = now()

    cond do
      s.obs != nil and t - s.obs_at < 4000 ->
        pending =
          cond do
            hint == nil -> s.pending_draft
            s.pending_draft != nil and s.pending_draft.norm == hint.norm -> s.pending_draft
            s.pending_draft == nil and s.obs_hint != nil and s.obs_hint.norm == hint.norm -> nil
            true -> hint
          end

        {:noreply, %{s | pending_draft: pending}}

      s.proposal != nil and not expired?(s.proposal.deadline) ->
        cond do
          hint != nil and s.proposal.norm == hint.norm ->
            {:noreply, %{s | pending_draft: nil}}

          hint != nil and is_pid(s.proposal.result) and t - s.obs_at < 7500 ->
            {:noreply, %{s | pending_draft: hint}}

          hint != nil and t - s.obs_at < 7500 ->
            {:noreply, start_spec(%{s | pending_draft: nil}, hint)}

          hint == nil and (s.proposal.norm != nil or t - s.obs_at < 800) ->
            {:noreply, s}

          true ->
            {:noreply, s |> clear_prefetch() |> start_observe(hint)}
        end

      true ->
        {:noreply, s |> clear_prefetch() |> start_observe(hint)}
    end
  end

  def handle_cast(%{id: id} = cmd, s) do
    cond do
      MapSet.member?(s.accepted, id) -> reject(s, id, "duplicate_command_id")
      MapSet.size(s.accepted) >= 256 -> reject(s, id, "command_limit")
      s.handoff_task != nil -> reject(s, id, "step_failed", :handoff_in_progress)
      true -> intent(cmd, %{s | accepted: MapSet.put(s.accepted, id)})
    end
  end

  defp reject(s, id, code, raw \\ nil) do
    if raw, do: log_error(s, code, raw)
    push(s, Map.put(P.error(code), :command_id, id))
    {:noreply, s}
  end

  defp emit_idle(s, id),
    do: emit(s, "status", %{state: "idle", step: 0, detail: nil, command_id: id})

  # From admission through the receipt only the latest intent can change.
  defp intent(request, %{acting: true, pending: %{id: old_id}} = s) when old_id != request.id do
    maybe_cancel_act(s)
    deferred = [old_id | s.deferred_idle]
    {:noreply, %{s | pending: request, cancel_current: true, deferred_idle: deferred}}
  end

  defp intent(request, %{acting: true} = s) do
    maybe_cancel_act(s)
    {:noreply, %{s | pending: request, cancel_current: true}}
  end

  defp intent(cmd, s) do
    if s.timer != nil and is_binary(s[:id]) and s.id != cmd.id, do: emit_idle(s, s.id)

    SystemsClock.cancel_timer(s.timer)
    SystemsClock.cancel_timer(s.idle_prefetch)
    if s.worker, do: Proc.exit(s.worker, :kill)
    kill_aim(s.aim_pid)
    timer = SystemsClock.start_timer(45_000, Proc.self(), :command)
    s = Map.merge(s, %{worker: nil, timer: timer, id: cmd.id, cancel_current: false})
    s = %{s | deferred_idle: [], idle_prefetch: nil, aim_pid: nil}

    if s.obs do
      {:noreply, %{s | obs_hint: nil, pending_draft: nil, queued_cmd: cmd}}
    else
      {:noreply, first_step(s, cmd, 0)}
    end
  end

  @impl true
  def handle_call(
        {pid, :begin_act, deadline, action_id},
        {pid, _},
        %{worker: pid, acting: false, pending: nil} = s
      ) do
    if expired?(deadline),
      do: {:reply, :expired, s},
      else: {:reply, {:ok, action_id}, %{s | acting: true, acting_action_id: action_id}}
  end

  def handle_call({pid, :end_act, barrier}, {pid, _}, %{worker: pid, acting: true} = s) do
    for id <- Enum.reverse(s.deferred_idle), do: emit_idle(s, id)

    next = %{
      s
      | acting: false,
        acting_action_id: nil,
        pending: nil,
        cancel_current: false,
        deferred_idle: []
    }

    next = %{next | worker: nil, barrier: barrier}

    cond do
      s.pending != nil -> {:reply, :stop, elem(intent(s.pending, next), 1)}
      s.cancel_current -> {:reply, :stop, elem(finish(next, nil, false, nil, nil, s.id), 1)}
      true -> {:reply, :continue, %{next | worker: pid}}
    end
  end

  def handle_call(_, _, s), do: {:reply, :abort, s}

  @impl true
  def handle_info({:DOWN, _, :process, pid, _}, %{owner: pid} = s), do: {:stop, :normal, s}

  def handle_info(msg, %{handoff_task: %{pid: pid, timer: ref}} = s) do
    case msg do
      {^pid, :handoff_result, result} -> finish_handoff(s, result)
      {:EXIT, ^pid, _} -> finish_handoff(s, :exit)
      {:timeout, ^ref, {:handoff_timeout, ^pid}} -> finish_handoff(s, :timeout)
      _ -> {:noreply, s}
    end
  end

  def handle_info(:beat, %{beating: _} = s), do: interrupted(s, :transport_error)

  def handle_info(:beat, s) do
    parent = Proc.self()
    pid = Proc.spawn_link(fn -> Proc.send(parent, {:beat, s.device.heartbeat(s.target)}) end)
    schedule()
    {:noreply, Map.merge(s, %{beating: pid, beat_sent_at: now()})}
  end

  def handle_info({:beat, :ok}, s) do
    rtt = if sent = s[:beat_sent_at], do: max(0, now() - sent), else: s[:device_rtt_ms]
    {:noreply, s |> Map.drop([:beating, :beat_sent_at]) |> Map.put(:device_rtt_ms, rtt)}
  end

  def handle_info({:beat, {:error, r}}, s), do: interrupted(s, r)

  def handle_info({:event, pid, event}, %{worker: pid} = s) do
    push(s, event)
    {:noreply, s}
  end

  def handle_info({:event, _, %{type: "step", receipt: %{"outcome" => "unknown"}} = event}, s) do
    push(s, event)
    lost(s, "outcome_unknown")
  end

  def handle_info({:obs, pid, {:error, c}, _}, %{obs: pid} = s) when c in @fatal,
    do: lost(%{s | obs: nil}, c)

  def handle_info({:obs, pid, result, captured_at}, %{obs: pid, queued_cmd: cmd} = s)
      when cmd != nil do
    proposal = proposal(result, captured_at)
    waited = now() - max(cmd.received_at, s.obs_at)
    {:noreply, first_step(%{s | obs: nil, proposal: proposal}, cmd, waited)}
  end

  def handle_info({:obs, pid, {:ok, _} = result, captured_at}, %{obs: pid} = s) do
    hint = s.pending_draft || s.obs_hint
    base = Map.merge(s, @prefetch_zero)

    if proposal = proposal(result, captured_at) do
      ready = %{base | proposal: proposal, obs_at: s.obs_at}
      {:noreply, if(hint, do: start_spec(ready, hint), else: ready)}
    else
      {:noreply, base}
    end
  end

  def handle_info({:obs, pid, _, _}, %{obs: pid} = s) do
    retry = s.pending_draft != nil and s.pending_draft.norm != (s.obs_hint && s.obs_hint.norm)
    s = %{s | obs: nil, obs_at: nil}

    {:noreply,
     if(retry,
       do: start_observe(s, s.pending_draft),
       else: %{s | obs_hint: nil, pending_draft: nil}
     )}
  end

  def handle_info(
        {:timeout, ref, :idle_prefetch},
        %{idle_prefetch: ref, timer: nil, handoff_task: nil, obs: nil, proposal: nil} = s
      ),
      do: {:noreply, start_observe(%{s | idle_prefetch: nil}, nil)}

  def handle_info({:timeout, ref, :proposal}, %{proposal: %{timer: ref}} = s) do
    {:noreply, if(s.queued_cmd, do: resume_command(s), else: clear_prefetch(s))}
  end

  def handle_info({:spec, pid, result}, %{proposal: %{result: pid} = p} = s) do
    done_norm = p.norm

    p =
      case result do
        {:ok, _, _, _, _} -> %{p | result: result}
        _ -> %{p | result: nil, norm: nil, exact_text: nil}
      end

    s = maybe_aim(%{s | proposal: p}, result)

    cond do
      s.queued_cmd != nil ->
        {:noreply, resume_command(%{s | pending_draft: nil})}

      s.pending_draft != nil and s.pending_draft.norm != done_norm and not expired?(p.deadline) ->
        hint = s.pending_draft
        {:noreply, start_spec(%{s | pending_draft: nil}, hint)}

      true ->
        {:noreply, %{s | pending_draft: nil}}
    end
  end

  def handle_info({:EXIT, pid, _}, %{obs: pid} = s),
    do: handle_info({:obs, pid, {:error, :failed}, now()}, s)

  def handle_info({:EXIT, pid, _}, %{proposal: %{result: pid}} = s),
    do: handle_info({:spec, pid, nil}, s)

  def handle_info({:EXIT, pid, _}, %{worker: pid} = s), do: finish(s, "command_failed")
  def handle_info({:timeout, ref, :command}, %{timer: ref} = s), do: finish(s, "command_timeout")

  def handle_info({pid, {:handoff, req}}, %{worker: pid, acting: false, pending: nil} = s) do
    SystemsClock.cancel_timer(s.timer)
    closed = close_device(s)
    s = %{s | target: nil, worker: nil, timer: nil}

    if closed == :ok && s[:handoff] do
      parent = Proc.self()
      pid = Proc.spawn_link(fn -> submit(parent, s, req) end)
      ref = SystemsClock.start_timer(5000, parent, {:handoff_timeout, pid})
      req = Map.put(HandoffPort.notice(req), :step, req.step)
      {:noreply, %{s | handoff_task: %{pid: pid, timer: ref, req: req}}}
    else
      handoff_failed(s, :unavailable)
    end
  end

  def handle_info({pid, {:error, r, h}}, %{worker: pid} = s), do: finish(s, code(r), false, r, h)
  def handle_info({pid, {:error, r}}, %{worker: pid} = s), do: finish(s, code(r), false, r)
  def handle_info({pid, {:finish, nil, h}}, %{worker: pid} = s), do: finish(s, nil, true, nil, h)
  def handle_info({pid, {:finish, c, h}}, %{worker: pid} = s), do: finish(s, c, false, nil, h)

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_, s) do
    cancel(s)
    close_device(s)

    if task = s.handoff_task, do: cancel(%{worker: task.pid, timer: task.timer})
    unless s.handed_off, do: status(s, "stopped")
  end

  defp close_device(s) do
    if s[:target] && s[:beating], do: Proc.exit(s.beating, :kill)
    if s[:target], do: s.device.close(s.target)
  catch
    _, _ -> {:error, :transport_error}
  end

  defp finish_handoff(%{handoff_task: task} = s, result) do
    if result == :timeout, do: Proc.exit(task.pid, :kill)
    SystemsClock.cancel_timer(task.timer)
    s = %{s | handoff_task: nil}

    if result == :ok or match?({:ok, _}, result) do
      status(s, "handed_off", task.req.step)
      emit(s, "handoff", Map.delete(task.req, :step))
      {:stop, :normal, %{s | handed_off: true}}
    else
      handoff_failed(s, result)
    end
  end

  defp handoff_failed(s, result) do
    push(s, Map.put(P.error(handoff_error(result)), :command_id, s.id))
    {:stop, :normal, s}
  end

  defp submit(parent, s, req) do
    result =
      attempt(fn ->
        s.handoff.delegate(Map.drop(s, ~w(standing_memory recent_commands)a), req)
      end)

    Proc.send(parent, {Proc.self(), :handoff_result, result})
  end

  defp attempt(fun) do
    fun.()
  catch
    kind, _ -> {:error, {:exception, kind}}
  end

  defp handoff_error({:error, reason}), do: handoff_error(reason)
  defp handoff_error({:ignored, _}), do: "permission_denied"

  defp handoff_error(r) when r in [:unauthorized, :forbidden, :not_found, :operator_group],
    do: "permission_denied"

  defp handoff_error(_), do: "transport_error"

  defp schedule, do: SystemsClock.send_after(Proc.self(), :beat, 2500)

  defp clear_prefetch(s) do
    SystemsClock.cancel_timer(s.idle_prefetch)
    if s.obs, do: Proc.exit(s.obs, :kill)
    if s.proposal, do: SystemsClock.cancel_timer(s.proposal.timer)
    kill_spec(s.proposal)
    kill_aim(s[:aim_pid])
    Map.merge(s, @prefetch_zero)
  end

  defp cancel(s) do
    SystemsClock.cancel_timer(s[:timer])
    if s[:worker], do: Proc.exit(s.worker, :kill)
    kill_aim(s[:aim_pid])
    if s[:proposal] || s[:obs] || s[:idle_prefetch], do: clear_prefetch(s)
  end

  defp kill_spec(%{result: pid}) when is_pid(pid), do: Proc.exit(pid, :kill)
  defp kill_spec(_), do: :ok

  defp kill_aim(pid) when is_pid(pid), do: Proc.exit(pid, :kill)
  defp kill_aim(_), do: :ok

  defp maybe_aim(
         %{queued_cmd: nil, worker: nil, acting: false, target: target, proposal: p} = s,
         {:ok, %{"type" => type, "x" => x, "y" => y}, _, _, _}
       )
       when target != nil and type in @aim_actions and is_number(x) and is_number(y) do
    pt = {x, y}

    if P.supports?(target[:capabilities], "point") and not expired?(p.deadline) and
         p[:aimed_pt] != pt do
      kill_aim(s[:aim_pid])
      device = s.device

      payload = %{
        action_id: Proc.uuid(),
        action: %{"type" => "point", "x" => x, "y" => y},
        expected_frame_seq: p.frame["frame_seq"],
        expected_geom_gen: p.frame["geom_gen"],
        anchor_window_id: get_in(p.frame, ["active_window", "window_id"])
      }

      pid = Proc.spawn(fn -> attempt(fn -> device.act(target, payload) end) end)
      %{s | proposal: Map.put(p, :aimed_pt, pt), aim_pid: pid}
    else
      s
    end
  end

  defp maybe_aim(s, _), do: s

  defp code(r) when is_atom(r), do: code(Atom.to_string(r))
  defp code(r), do: if(r in @errors, do: r, else: "step_failed")

  defp raw_reason({:exception, k}) when k in [:error, :exit, :throw], do: "exception_#{k}"
  defp raw_reason(r) when r in @raw_reasons, do: r

  defp raw_reason(r) when is_atom(r) and r not in [nil, true, false] do
    if (s = Atom.to_string(r)) =~ ~r/\A[a-z0-9_]{1,40}\z/, do: s, else: "other"
  end

  defp raw_reason(_), do: "other"

  defp log_error(s, c, r) do
    raw = raw_reason(r)
    Logger.warning("live_control.error session_id=#{s.session_id} code=#{c} raw_reason=#{raw}")
  end

  defp maybe_cancel_act(%{
         cancel_current: false,
         acting_action_id: action_id,
         target: target,
         device: device
       })
       when is_binary(action_id) and action_id != "" and target != nil do
    if function_exported?(device, :cancel_act, 2) do
      Proc.spawn(fn -> attempt(fn -> device.cancel_act(target, %{action_id: action_id}) end) end)
    end

    :ok
  end

  defp maybe_cancel_act(_), do: :ok

  defp lost(s, r, raw \\ nil) do
    c = code(r)
    log_error(s, c, raw || r)

    case c do
      "user_takeover" -> status(s, "paused_user_takeover")
      c -> push(s, P.error(c))
    end

    {:stop, :normal,
     %{
       s
       | acting: false,
         acting_action_id: nil,
         pending: nil,
         cancel_current: false,
         deferred_idle: []
     }}
  end

  defp interrupted(%{acting: true} = s, reason), do: lost(s, "outcome_unknown", reason)
  defp interrupted(s, reason), do: lost(s, reason)

  defp finish(s, code, warm \\ false, raw \\ nil, hist \\ nil, settled_id \\ nil)

  defp finish(%{acting: true} = s, c, _warm, raw, _hist, _settled_id)
       when c in ~w(command_failed command_timeout step_failed),
       do: interrupted(s, raw || c)

  defp finish(s, c, _warm, raw, _hist, _settled_id) when c in @fatal, do: lost(s, c, raw)

  defp finish(s, code, warm, raw, hist, settled_id) do
    SystemsClock.cancel_timer(s.timer)
    if s.worker, do: Proc.exit(s.worker, :kill)

    if code, do: log_error(s, code, raw || code)

    if code == "secure_input" do
      status(s, "paused_secure_input")
      push(s, Map.put(P.error(code), :command_id, s.id))
    else
      for id <- Enum.reverse(s.deferred_idle), do: emit_idle(s, id)
      if s.pending, do: emit_idle(s, s.pending.id)
      if code, do: push(s, Map.put(P.error(code), :command_id, s.id))
      if is_binary(settled_id), do: emit_idle(s, settled_id), else: status(s, "idle")
    end

    idle = if warm && is_nil(code), do: SystemsClock.start_timer(200, Proc.self(), :idle_prefetch)
    recent = record_cmd(s.recent_commands, code || (warm && "done"), hist)

    s = %{
      clear_prefetch(s)
      | worker: nil,
        timer: nil,
        acting: false,
        acting_action_id: nil,
        pending: nil
    }

    s = %{s | cancel_current: false, deferred_idle: [], idle_prefetch: idle}
    {:noreply, %{s | recent_commands: recent}}
  end

  defp record_cmd(list, outcome, hist) when is_binary(outcome) do
    keys =
      ~w(action target key repeat name system dx dy submit typed_len url steps until outcome)a

    acts = for a <- Enum.take(hist || [], -3), do: Map.take(a, keys)
    if acts == [], do: list, else: Enum.take(list ++ [%{actions: acts, outcome: outcome}], -3)
  end

  defp record_cmd(list, _, _), do: list

  defp push(s, event), do: Proc.send(s.owner, {:event, Proc.self(), event})
  defp emit(s, type, attrs), do: push(s, P.event(type, attrs))
  defp status(s, state, n \\ 0), do: emit(s, "status", %{state: state, step: n, detail: nil})

  @doc false
  def normalize_draft(nil), do: nil

  def normalize_draft(text) do
    text
    |> String.downcase()
    |> String.replace(~r/\A[\s.,!?;:。，！？；：、…]+|[\s.,!?;:。，！？；：、…]+\z/u, "")
    |> String.replace(~r/\s+/u, " ")
    |> String.replace(~r/(?<=[\p{Han}])\s+|\s+(?=[\p{Han}])/u, "")
    |> case do
      "" -> nil
      norm -> norm
    end
  end

  defp start_observe(s, hint) do
    SystemsClock.cancel_timer(s.idle_prefetch)
    parent = Proc.self()

    pid =
      Proc.spawn_link(fn ->
        Proc.send(parent, {:obs, Proc.self(), observe(s, s.barrier), now()})
      end)

    %{s | obs: pid, obs_at: now(), obs_hint: hint, pending_draft: nil, idle_prefetch: nil}
  end

  # One timer covers the frame, the draft and any command waiting for its result.
  defp proposal({:ok, frame}, captured_at) do
    deadline = captured_at + 8000
    remaining = deadline - now()

    if remaining > 0 do
      timer = SystemsClock.start_timer(remaining, Proc.self(), :proposal)

      %{frame: frame, captured_at: captured_at, deadline: deadline, timer: timer}
      |> Map.merge(%{norm: nil, exact_text: nil, result: nil})
    end
  end

  defp proposal(_, _), do: nil

  defp start_spec(%{proposal: p} = s, hint) do
    t = now()

    if t >= p.deadline do
      s |> clear_prefetch() |> start_observe(hint)
    else
      kill_spec(p)
      dl = min(p.captured_at + 10_000, max(p.deadline, t + 2_500))

      p =
        if dl > p.deadline do
          SystemsClock.cancel_timer(p.timer)

          %{
            p
            | deadline: dl,
              timer: SystemsClock.start_timer(max(1, dl - t), Proc.self(), :proposal)
          }
        else
          p
        end

      parent = Proc.self()
      f = p.frame

      pid =
        Proc.spawn_link(fn ->
          ctx = context(Map.merge(s, %{history: [], step: 0, stuck: 0, speculating?: true}), f)
          result = attempt(fn -> infer(ctx, hint.exact_text, f) end)
          Proc.send(parent, {:spec, Proc.self(), result})
        end)

      %{s | proposal: Map.merge(p, Map.put(hint, :result, pid))}
    end
  end

  # Processing starts here. Waiting for a matching model result is inference time.
  defp first_step(s, cmd, observe_ms) do
    cmd = Map.merge(cmd, %{queue_ms: now() - cmd.received_at, observe_ms: observe_ms})
    status(s, "observing", 1)
    p = s.proposal
    s = %{s | queued_cmd: cmd, pending_draft: nil}

    if p && is_pid(p.result) && p.norm == normalize_draft(cmd.text) && not expired?(p.deadline),
      do: s,
      else: resume_command(s)
  end

  defp resume_command(%{queued_cmd: nil} = s), do: s

  defp resume_command(%{queued_cmd: cmd, proposal: proposal} = s) do
    s = clear_prefetch(s)
    ctx = %{s | owner: Proc.self()}
    %{s | worker: Proc.spawn_link(fn -> run(ctx, cmd, proposal) end)}
  end

  defp confirmed(%{result: {:ok, _, %{recheck_pending: true}, _, _}}, _), do: nil

  defp confirmed(%{result: {:ok, action, _, _, _} = result} = p, text) do
    cond do
      action["type"] in ~w(click double_click right_click drag scroll key zoom) or
          (action["type"] == "wait" and is_integer(action["ms"])) ->
        if normalize_draft(text) == p.norm, do: result

      action["type"] in ~w(open_app done system) ->
        if is_binary(p.exact_text) and
             String.downcase(trim_safe_punct(text)) ==
               String.downcase(trim_safe_punct(p.exact_text)),
           do: result

      true ->
        if String.trim(text) == p.exact_text, do: result
    end
  end

  defp confirmed(_, _), do: nil

  defp trim_safe_punct(text),
    do: text |> String.trim() |> String.replace(~r/[.。!！]+\z/u, "") |> String.trim_trailing()

  defp expired?(deadline), do: deadline != nil and now() >= deadline

  defp with_base(%{ax_state: %{seq: seq} = ax}, opts) do
    if ocr_only_ax?(ax), do: opts, else: Map.put(opts, :ax_base_seq, seq)
  end

  defp with_base(_, opts), do: opts

  defp ocr_only_ax?(%{nodes: nodes}) when is_map(nodes),
    do: map_size(nodes) > 0 and Enum.all?(nodes, fn {_, n} -> n["role"] == "text" end)

  defp ocr_only_ax?(_), do: false

  # Only the command worker owns the baseline. Cancellation drops it with the worker.
  defp context(s, f) do
    update = unless s[:ax_mode] == "off", do: f["ax"]
    win_id = get_in(f, ["active_window", "window_id"])
    app = get_in(f, ["active_window", "app_name"])
    missed = s[:ax_missed] || 0

    keep_ax? =
      s[:ax_mode] != "off" and is_nil(update) and s[:ax_state] != nil and
        not ocr_only_ax?(s[:ax_state]) and not is_nil(win_id) and
        missed < 1 and f["geom_gen"] == s[:last_geom_gen] and win_id == s[:last_win_id]

    {ax, change} =
      if keep_ax?, do: {s[:ax_state], nil}, else: rebuild(s[:ax_state], update, f["frame_seq"])

    last = List.last(s.history)
    posted = match?(%{step: n, outcome: "posted"} when n == s.step, last)

    history =
      if posted && change,
        do: List.update_at(s.history, -1, &Map.put(&1, :ax_change, change)),
        else: s.history

    hash = :erlang.phash2(f["jpeg_base64"])
    stuck = if hash == s[:last], do: s.stuck + 1, else: 0

    no_effect_action? =
      posted and
        (last.action in @no_effect_actions or
           (last.action == "batch" and List.last(last[:steps] || []) in @no_effect_actions))

    no_effect? = no_effect_action? and last[:effect_changed] == false

    loop_sigs =
      if posted and last.action != "system" do
        action_sig =
          Map.take(
            last,
            ~w(action at dx dy key repeat name url typed_len submit system steps until completed_steps)a
          )

        state_digest = {hash, ax_state_digest(ax)}
        Enum.take((s[:loop_sigs] || []) ++ [{action_sig, state_digest}], -36)
      else
        s[:loop_sigs] || []
      end

    active_app? = is_binary(app) and String.trim(app) != ""

    ax_empty? =
      s[:ax_mode] != "off" and match?(%{nodes: n} when map_size(n) == 0, ax) and
        if(is_nil(update),
          do: s[:ax_empty?] == true,
          else: update["truncated"] == false and update["mode"] in ~w(full unchanged)
        )

    private =
      s[:private_ui] || s.target[:device_context] != nil || ax != nil || active_app? ||
        s[:recent_commands] not in [nil, []]

    ctx = %{s | step: s.step + 1, history: history, stuck: stuck}

    Map.merge(ctx, %{
      ax_state: ax,
      ax_empty?: ax_empty?,
      ax_missed: if(keep_ax?, do: missed + 1, else: 0),
      no_effect?: no_effect?,
      loop_sigs: loop_sigs,
      last: hash,
      last_geom_gen: f["geom_gen"],
      last_win_id: win_id,
      private_ui: private
    })
  end

  defp ax_state_digest(%{nodes: nodes}) when is_map(nodes), do: :erlang.phash2(nodes)
  defp ax_state_digest(_), do: nil

  @doc false
  def detect_cycle(sigs, max_period \\ 12, repeats \\ 2, min_loop \\ 6)
      when is_list(sigs) and is_integer(max_period) and max_period >= 1 and
             is_integer(repeats) and repeats >= 2 and is_integer(min_loop) and min_loop >= 1 do
    len = length(sigs)

    Enum.find_value(1..max_period, 0, fn p ->
      n = max(p * repeats, min_loop)

      if len >= n do
        tail = Enum.take(sigs, -n)
        if periodic?(tail, p), do: p, else: nil
      else
        nil
      end
    end)
  end

  defp periodic?(tail, p) do
    tail
    |> Enum.zip(Enum.drop(tail, p))
    |> Enum.all?(fn {a, b} -> a == b end)
  end

  defp rebuild(prev, %{"v" => 1, "upsert" => add, "remove" => del, "truncated" => cut} = ax, seq)
       when is_boolean(cut) and length(add) <= 50 and length(del) <= 50 do
    base = Map.get(ax, "base_seq", :missing)

    case {ax["mode"], prev} do
      {"unchanged", %{seq: ^base} = state} when is_integer(base) and add == [] and del == [] ->
        change = if cut, do: "unchanged_truncated", else: "unchanged"

        if ocr_only_ax?(state) do
          {%{seq: seq, nodes: %{}}, change}
        else
          {%{state | seq: seq}, change}
        end

      {"unchanged", state} when base in [nil, :missing] and add == [] and del == [] ->
        if ocr_only_ax?(state) do
          change = if cut, do: "unchanged_truncated", else: "unchanged"
          {%{seq: seq, nodes: %{}}, change}
        else
          {nil, nil}
        end

      {"clear", _} when base in [nil, :missing] and add == [] and del == [] ->
        {nil, "clear"}

      {"full", _} when base in [nil, :missing] and del == [] ->
        merge_nodes(%{}, add, del, seq, "full")

      {"delta", %{seq: ^base, nodes: nodes}} when is_integer(base) ->
        merge_nodes(nodes, add, del, seq, "+#{length(add)}/-#{length(del)}")

      _ ->
        {nil, nil}
    end
  end

  defp rebuild(_, _, _), do: {nil, nil}

  defp merge_nodes(nodes, add, del, seq, change) do
    with true <- Enum.all?(del, &(is_integer(&1) and &1 >= 0)),
         pairs = Enum.map(add, &node_pair/1),
         false <- nil in pairs,
         updates = Map.new(pairs),
         true <- map_size(updates) == length(add) do
      kept = nodes |> Map.drop(del ++ Map.keys(updates)) |> Enum.take(50 - length(add))
      {%{seq: seq, nodes: Map.merge(Map.new(kept), updates)}, change}
    else
      _ -> {nil, nil}
    end
  end

  @roles ~w(button text_field search_field link tab menu_item checkbox radio popup row cell text)
  defp node_pair(node) do
    with %{"id" => id, "role" => role, "rect_pt" => rect} <- node,
         true <- is_integer(id) and id >= 0 and role in @roles,
         true <- is_boolean(node["focused"]) and is_boolean(node["enabled"]),
         %{"x" => x, "y" => y, "width" => w, "height" => h} <- rect,
         true <-
           Enum.all?([x, y, w, h], &(is_number(&1) and abs(&1) <= 1_000_000)) and w > 0 and h > 0,
         label = node["label"],
         true <- is_nil(label) or is_binary(label) do
      fields = Map.take(node, ~w(role enabled focused))
      control = Map.put(fields, "rect_pt", Map.take(rect, ~w(x y width height)))

      if label && role not in ~w(text_field search_field),
        do: {id, Map.put(control, "label", String.byte_slice(label, 0, 48))},
        else: {id, control}
    else
      _ -> nil
    end
  end

  defp controls(%{ax_state: %{nodes: nodes}}), do: Map.values(nodes)
  defp controls(_), do: []

  defp infer(ctx, text, f) do
    start = now()

    hints = %{"ax_controls" => controls(ctx), "device_context" => ctx.target[:device_context]}
    f = Map.merge(Map.delete(f, "ax"), hints)
    f = Map.put(f, :platform, ctx.target[:platform])
    f = Map.put(f, :capabilities, ctx.target[:capabilities])
    f = Map.put(f, :standing_memory, ctx[:standing_memory])
    f = Map.put(f, :recent_commands, ctx[:recent_commands])

    history = ctx.history |> Enum.take(-6) |> Enum.map(&Map.delete(&1, :step))

    with {:ok, a, meta} <- ctx.model.next_action(ctx, text, f, history),
         space = meta[:coord_space] || ctx.model.coord_space(ctx),
         {:ok, a} <- project_action(a, space, f) do
      {:ok, a, meta, space, meta[:model_ms] || meta[:elapsed_ms] || now() - start}
    end
  end

  # Reject before coordinate projection or speculative aiming. A draft only
  # consumes a rejection when the command confirms it.
  defp project_action(a, space, f) do
    if supported?(f, a),
      do: P.project(a, space, f),
      else: {:ok, %{"type" => a["type"], rejected: "unsupported_action"}}
  end

  defp supported?(%{capabilities: nil}, _), do: true
  defp supported?(%{platform: "windows"}, %{"type" => "wait", "until" => _}), do: false

  defp supported?(f, %{"type" => "batch", "steps" => steps}),
    do: P.supports?(f.capabilities, "batch") and Enum.all?(steps, &supported?(f, &1))

  defp supported?(f, a), do: P.supports?(f.capabilities, a["type"])

  defp run(s, cmd, proposal) do
    ctx =
      Map.merge(s, cmd)
      |> Map.merge(%{history: [], step: 0, rejected: 0, stuck: 0, loop_sigs: []})

    result = attempt(fn -> loop(ctx, s.barrier, nil, proposal) end)
    Proc.send(s.owner, {Proc.self(), result})
  end

  defp observe(s, opts) do
    case s.device.frame_req(s.target, with_base(s, Map.put(opts, :crop, s.crop))) do
      {:ok, f} -> validate(f, opts) || {:error, "invalid_frame"}
      {:error, r} -> {:error, if(code(r) in @fatal, do: code(r), else: r)}
    end
  catch
    _, _ -> {:error, "transport_error"}
  end

  defp validate(%{"user_takeover" => true}, _), do: {:error, "user_takeover"}
  defp validate(%{"secure_input" => true}, _), do: {:error, "secure_input"}

  defp validate(f, opts) do
    with %{"secure_input" => false, "frame_seq" => n, "capture_ts_ms" => t} <- f,
         true <- is_integer(n) and n >= Map.get(opts, :min_frame_seq, 0),
         true <- is_number(t) and t >= Map.get(opts, :min_capture_ts_ms, 0),
         true <-
           is_integer(f["geom_gen"]) and is_binary(f["jpeg_base64"]) and f["jpeg_base64"] != "",
         {:ok, _} <- P.to_screen_point(0, 0, :pixel, f),
         do: {:ok, f},
         else: (_ -> nil)
  end

  defp loop(s, opts, frame, proposal \\ nil)
  defp loop(%{step: 12} = s, _, _, _), do: {:finish, "max_steps", s.history}
  defp loop(%{rejected: 3} = s, _, _, _), do: {:finish, "too_many_rejections", s.history}

  defp loop(s, opts, frame, proposal) do
    start = if s.step == 0, do: s.received_at, else: now()
    if s.step > 0, do: status(s, "observing", s.step + 1)
    proposal = if proposal && not expired?(proposal.deadline), do: proposal
    frame = if proposal, do: {:ok, proposal.frame}, else: frame
    predicted = confirmed(proposal, s.text)
    observing = now()

    with {:ok, f} <- frame || observe(s, opts),
         observe_ms = if(frame, do: 0, else: now() - observing),
         ctx = context(s, f),
         0 <- detect_cycle_or_log(ctx, s),
         model_ctx = Map.delete(ctx, :typed_inputs),
         {:ok, a, meta, space, model_ms} <- predicted || infer(model_ctx, s.text, f) do
      cached = if s.step == 0, do: "prefetch", else: "piggyback"

      timing = %{
        start: start,
        provider: meta[:provider],
        model: meta[:model] || s.model.model_id(model_ctx),
        coord_space: space,
        fallback: meta[:fallback] == true,
        frame_source: if(frame, do: cached, else: "fetch"),
        queue_ms: if(s.step == 0, do: s.queue_ms, else: 0),
        observe_ms: observe_ms + if(s.step == 0, do: s.observe_ms, else: 0),
        speculated: predicted != nil,
        ttft_ms: meta[:ttft_ms],
        model_ms: model_ms,
        act_ms: nil
      }

      sticky = ctx[:fallback] == true or meta[:sticky_fallback] == true
      ctx = Map.put(ctx, :fallback, sticky)

      case admit(s, a, proposal && proposal.deadline) do
        :expired ->
          loop(s, opts, nil)

        {:rejected, reason} ->
          retry_rejected(ctx, a, reason, opts)

        :ok ->
          next(ctx, a, f, timing, opts)

        {:ok, action_id} ->
          next(ctx, a, f, timing, opts, action_id)

        :abort ->
          :abort
      end
    else
      {:loop_detected, history} -> {:finish, "max_steps", history}
      {:error, r} -> {:error, r, s.history}
    end
  end

  defp detect_cycle_or_log(ctx, s) do
    case detect_cycle(ctx.loop_sigs) do
      0 ->
        0

      period ->
        Logger.info(
          "live_control.loop_detected session_id=#{s.session_id} period=#{period} step=#{s.step}"
        )

        {:loop_detected, ctx.history}
    end
  end

  defp admit(_s, %{rejected: reason}, deadline),
    do: if(expired?(deadline), do: :expired, else: {:rejected, reason})

  defp admit(_s, %{"type" => type}, deadline) when type in ~w(done handoff zoom),
    do: if(expired?(deadline), do: :expired, else: :ok)

  defp admit(_s, %{"type" => "wait", "ms" => _}, deadline),
    do: if(expired?(deadline), do: :expired, else: :ok)

  defp admit(s, _, deadline) do
    action_id = Proc.uuid()
    Server.call(s.owner, {Proc.self(), :begin_act, deadline, action_id}, :infinity)
  end

  defp next(s, %{"type" => "done", "say" => say} = a, _, timing, _) do
    step(s, a, timing, nil, nil)
    complete(s, say, s.step - 1)
  end

  defp next(s, %{"type" => "handoff"} = a, _, timing, _) do
    step(s, a, timing, nil, nil)
    reason = String.downcase(String.trim(to_string(a["reason"] || "")))

    if reason in @handoff_reasons do
      {:handoff,
       %{
         command_id: s.id,
         text: s.text,
         reason: if(s.private_ui, do: "complex", else: reason),
         summary: if(s.private_ui, do: "Handed off to Worker", else: a["summary"]),
         step: s.step,
         typed_inputs: if(s[:standing_memory] in [nil, []], do: s[:typed_inputs] || [], else: []),
         confirmed_steps:
           for(%{outcome: "posted"} = e <- s.history, do: Map.take(e, [:step, :action, :outcome]))
       }}
    else
      complete(s, "Could not hear clearly or find the target. Please try again.", s.step - 1)
    end
  end

  defp next(s, %{"type" => "wait", "ms" => ms} = a, _, timing, opts) do
    SystemsClock.sleep(ms)
    step(s, a, timing, nil, nil)
    loop(s, opts, nil)
  end

  defp next(s, %{"type" => "zoom"} = a, _, timing, opts) do
    rect = %{x: a["x"], y: a["y"], width: a["x2"] - a["x"], height: a["y2"] - a["y"]}

    if rect.width > 0 and rect.height > 0 do
      step(s, %{type: "zoom", zoom_rect: rect}, timing, nil, nil)
      loop(s, Map.put(opts, :zoom_rect, rect), nil)
    else
      {:finish, "bounds", s.history}
    end
  end

  defp next(s, a, f, timing, opts, action_id) do
    status(s, "acting", s.step)
    id = action_id || Proc.uuid()
    terminal = a["done"] == true
    say = a["say"]
    device_action = Map.drop(a, ~w(done say))
    is_batch? = device_action["type"] == "batch"

    verify_terminal? =
      terminal and
        if is_batch? do
          case List.last(device_action["steps"] || []) do
            %{"type" => last_type} -> last_type in @no_effect_actions
            _ -> false
          end
        else
          device_action["type"] in @no_effect_actions
        end

    payload = %{
      action_id: id,
      action: device_action,
      expected_frame_seq: f["frame_seq"],
      expected_geom_gen: f["geom_gen"],
      anchor_window_id: get_in(f, ["active_window", "window_id"])
    }

    payload =
      if not terminal or verify_terminal? or is_batch?,
        do: Map.put(payload, :return_frame_after_ms, 80),
        else: payload

    sent = now()

    receipt =
      case s.device.act(s.target, with_base(s, payload)) do
        {:ok, %{"action_id" => ^id} = r} -> r
        {:error, r} -> failure(id, code(r), sent)
        _ -> failure(id, "transport_error", sent)
      end

    timing = %{timing | act_ms: now() - sent}
    fields = ~w(action_id outcome reason post_action_ts_ms elapsed_ms snapped_ax cursor_pt)
    snap = receipt["snapped_ax"]
    point = if is_map(snap), do: Map.take(snap, ~w(role pt))
    public = Map.new(fields, &{&1, receipt[&1]}) |> Map.put("snapped_ax", point)

    public =
      public
      |> then(fn p ->
        if is_boolean(receipt["effect_changed"]),
          do: Map.put(p, "effect_changed", receipt["effect_changed"]),
          else: p
      end)
      |> put_if_int("completed_steps", receipt["completed_steps"])
      |> put_if_int("total_steps", receipt["total_steps"])

    step(s, device_action, timing, id, public)

    partial_batch? =
      is_batch? and is_integer(receipt["completed_steps"]) and
        is_integer(receipt["total_steps"]) and
        receipt["completed_steps"] < receipt["total_steps"]

    case receipt do
      %{"outcome" => "posted", "post_action_ts_ms" => ts} when is_number(ts) ->
        new_inputs = collect_typed_inputs(device_action, receipt["completed_steps"])
        inputs = Enum.reduce(new_inputs, s[:typed_inputs] || [], &[&1 | &2])
        s = if new_inputs == [], do: s, else: Map.put(s, :typed_inputs, inputs)
        history = s.history ++ [history_entry(s.step, device_action, receipt, f)]
        barrier = %{min_capture_ts_ms: ts, min_frame_seq: f["frame_seq"] + 1}

        case validate(receipt["next_frame"], barrier) do
          {:error, r} ->
            {:error, r, history}

          next ->
            with :continue <- end_act(s, barrier) do
              if terminal and not partial_batch? and
                   not (verify_terminal? and receipt["effect_changed"] == false) do
                complete(%{s | history: history}, say || "Done", s.step)
              else
                loop(%{s | history: history, rejected: 0}, barrier, next)
              end
            end
        end

      %{"outcome" => "rejected", "reason" => r} when r in @fatal or r == "secure_input" ->
        {:error, r, s.history}

      %{"outcome" => "rejected", "reason" => r}
      when r in ["stale_target", "geom_changed", "wait_timeout"] or
             (r == "unsupported_action" and is_map(s.target.capabilities)) ->
        with :continue <- end_act(s, %{}), do: retry_rejected(s, device_action, r, opts)

      %{"outcome" => "rejected", "reason" => r} ->
        with :continue <- end_act(s, %{}), do: {:error, r, s.history}

      _ ->
        {:error, "outcome_unknown", s.history}
    end
  end

  defp retry_rejected(s, a, reason, opts) do
    opts = if reason == "geom_changed", do: Map.delete(opts, :zoom_rect), else: opts
    entry = %{step: s.step, action: a["type"], outcome: "rejected", reason: reason}
    loop(%{s | history: s.history ++ [entry], rejected: s.rejected + 1}, opts, nil)
  end

  defp history_entry(step, a, receipt, f) do
    base = %{step: step, action: a["type"], outcome: "posted"} |> Map.merge(history_details(a))

    base =
      if is_boolean(receipt["effect_changed"]),
        do: Map.put(base, :effect_changed, receipt["effect_changed"]),
        else: base

    base =
      if is_integer(receipt["completed_steps"]) and is_integer(receipt["total_steps"]) and
           receipt["completed_steps"] < receipt["total_steps"] do
        base
        |> Map.put(:completed_steps, receipt["completed_steps"])
        |> Map.put(:total_steps, receipt["total_steps"])
        |> then(fn m ->
          if is_binary(receipt["reason"]) and receipt["reason"] in @reasons,
            do: Map.put(m, :reason, receipt["reason"]),
            else: m
        end)
      else
        base
      end

    base =
      case receipt["snapped_ax"] do
        %{"role" => r} when is_binary(r) and r != "" ->
          Map.put(base, :target, String.byte_slice(r, 0, 40))

        _ ->
          base
      end

    with x when is_number(x) <- a["x"],
         y when is_number(y) <- a["y"],
         {:ok, {nx, ny}} <- P.from_screen_point(x, y, :normalized_1000, f) do
      Map.put(base, :at, [nx, ny])
    else
      _ -> base
    end
  end

  defp history_details(%{"type" => "batch", "steps" => steps}) when is_list(steps),
    do: %{steps: Enum.map(steps, & &1["type"])}

  defp history_details(%{"type" => "key", "key" => k, "repeat" => r})
       when is_integer(r) and r > 1,
       do: %{key: k, repeat: r}

  defp history_details(%{"type" => "key", "key" => k}), do: %{key: k}
  defp history_details(%{"type" => "open_app", "name" => n}), do: %{name: n}

  defp history_details(%{"type" => "open_url", "url" => u}),
    do: if(o = url_origin(u), do: %{url: o}, else: %{})

  defp history_details(%{"type" => "type"} = a),
    do: %{typed_len: String.length(a["text"] || ""), submit: a["submit"] == true}

  defp history_details(%{"type" => "scroll", "dx" => dx, "dy" => dy}), do: %{dx: dx, dy: dy}
  defp history_details(%{"type" => "system", "action" => act}), do: %{system: act}

  defp history_details(%{"type" => "wait", "until" => u}) when is_binary(u),
    do: %{until: u}

  defp history_details(_), do: %{}

  defp put_if_int(map, key, val) when is_integer(val), do: Map.put(map, key, val)
  defp put_if_int(map, _, _), do: map

  defp collect_typed_inputs(%{"type" => "batch", "steps" => steps}, completed)
       when is_list(steps) do
    executed = if is_integer(completed), do: Enum.take(steps, max(completed, 0)), else: steps
    Enum.flat_map(executed, &collect_typed_inputs(&1, nil))
  end

  defp collect_typed_inputs(%{"type" => type} = a, _completed)
       when type in ~w(type open_url open_app) do
    case a["text"] || a["url"] || a["name"] do
      v when is_binary(v) and v != "" -> [v]
      _ -> []
    end
  end

  defp collect_typed_inputs(_, _), do: []

  defp url_origin(url) when is_binary(url) do
    with {:ok, %URI{scheme: s, host: h, port: p}} <- URI.new(url),
         true <- s in ["http", "https"] and is_binary(h) and h != "" do
      host = if String.contains?(h, ":"), do: "[#{h}]", else: h
      default? = p == nil or (s == "http" and p == 80) or (s == "https" and p == 443)
      origin = "#{s}://#{host}" <> if(default?, do: "", else: ":#{p}")
      if byte_size(origin) <= 268, do: origin, else: nil
    else
      _ -> nil
    end
  end

  defp url_origin(_), do: nil

  defp complete(s, say, steps) do
    emit(s, "say", %{command_id: s.id, text: say})
    emit(s, "done", %{command_id: s.id, say: say, steps: steps})
    {:finish, nil, s.history}
  end

  defp end_act(s, barrier), do: Server.call(s.owner, {Proc.self(), :end_act, barrier}, :infinity)

  defp failure(id, reason, sent) do
    unknown = reason in ["step_failed", "transport_error"]

    %{
      "action_id" => id,
      "elapsed_ms" => now() - sent,
      "outcome" => if(unknown, do: "unknown", else: "rejected"),
      "reason" => if(unknown, do: "transport_error", else: reason)
    }
  end

  defp step(s, a, timing, id, receipt) do
    type = a["type"] || a[:type]
    metrics = Map.drop(timing, [:start, :provider]) |> Map.put(:elapsed_ms, now() - timing.start)
    reason = receipt["reason"]
    outcome = receipt["outcome"]
    mac = receipt["elapsed_ms"]
    effect = receipt["effect_changed"]

    Logger.info(fn ->
      "live_control.step session_id=#{s.session_id} step=#{s.step} action=#{type} " <>
        "provider=#{timing.provider} mac_act_ms=#{inspect(if is_number(mac), do: mac)} " <>
        "outcome=#{if outcome in ~w(posted rejected unknown), do: outcome} " <>
        "reason=#{if reason in @reasons, do: reason} " <>
        "effect_changed=#{if is_boolean(effect), do: effect} " <>
        "device_rtt_ms=#{inspect(s[:device_rtt_ms])} " <>
        Enum.map_join(metrics, " ", fn {k, v} -> "#{k}=#{v || inspect(v)}" end)
    end)

    unless type in ~w(done handoff) do
      action = sanitize_step_action(a)
      event = %{command_id: s.id, step: s.step, action_id: id, action: action, receipt: receipt}
      emit(s, "step", Map.merge(event, metrics))
    end
  end

  defp sanitize_step_action(%{"type" => "batch", "steps" => steps} = a) when is_list(steps) do
    a
    |> Map.drop(~w(text name url key))
    |> Map.put("steps", Enum.map(steps, &Map.drop(&1, ~w(text name url key))))
  end

  defp sanitize_step_action(a), do: Map.drop(a, ~w(text name url key))

  defp now, do: SystemsClock.monotonic_time(:millisecond)
end
