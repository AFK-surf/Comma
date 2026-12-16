defmodule SalixVoice.LiveControl.Session do
  @moduledoc "One socket owns one lease, one heartbeat and at most one command."
  use SystemsRuntime.Server, restart: :temporary
  alias SystemsRuntime.{Proc, Server}
  alias SalixVoice.LiveControl.HandoffPort
  alias SalixVoice.LiveControl.Protocol, as: P
  require Logger
  require SystemsClock
  require SystemsRuntime.Proc

  @fatal ~w(user_takeover lease_lost screen_locked outcome_unknown)
  @errors @fatal ++
            ~w(secure_input permission_denied capture_failed unsupported_action transport_error invalid_frame)
  @reasons @errors ++ ~w(stale_target geom_changed duplicate_action_id bounds)

  def start_link(args), do: Server.start_link(__MODULE__, args)
  def prefetch(pid, draft \\ nil), do: Server.cast(pid, {:prefetch, draft})
  def cancel_command(pid), do: Server.cast(pid, :cancel_command)
  def command(pid, id, text), do: Server.cast(pid, {id, text})
  def stop(pid), do: Server.cast(pid, :stop)
  @impl true
  def init(s) do
    Proc.trap_exit(true)
    Proc.monitor(s.owner)
    state = %{worker: nil, timer: nil, acting: false, pending: nil, barrier: %{}}
    state = Map.merge(state, %{session_id: Proc.uuid(), handoff_task: nil, handed_off: false})
    {:ok, Map.merge(s, state), {:continue, :open}}
  end

  @impl true
  def handle_continue(:open, s) do
    case s.device.open(s, %{crop: s.crop, max_width: 1280, watchdog_ms: 5000}) do
      {:ok, target} ->
        state = Map.put(s, :target, target)
        start = %{session_id: s.session_id, model: s.model.model_id(s)}
        emit(s, "session.started", Map.put(start, :coord_space, s.model.coord_space(s)))
        status(s, "idle")
        schedule()
        {:noreply, start_prefetch(state, nil)}

      {:error, r} ->
        lost(s, r)
    end
  end

  @impl true
  def handle_cast(:stop, s), do: {:stop, :normal, s}

  def handle_cast(:cancel_command, %{timer: nil} = s), do: {:noreply, s}
  def handle_cast(:cancel_command, s), do: intent(:cancel, s)

  def handle_cast({:prefetch, _}, s) when s.timer != nil or s.handoff_task != nil,
    do: {:noreply, s}

  def handle_cast({:prefetch, draft}, s) do
    norm = normalize_draft(draft)
    upgrade = norm != nil and norm != s[:prefetch_draft]

    if s.worker != nil and now() - s.prefetch_at < 500 and not upgrade do
      {:noreply, s}
    else
      cancel(s)
      {:noreply, start_prefetch(s, if(norm, do: %{text: draft, norm: norm}))}
    end
  end

  def handle_cast({id, _}, %{handoff_task: %{}} = s) do
    push(s, Map.put(P.error("step_failed"), :command_id, id))
    {:noreply, s}
  end

  def handle_cast(cmd, s), do: intent({:command, cmd}, s)

  # From admission through the receipt only the latest intent can change.
  defp intent(request, %{acting: true} = s), do: {:noreply, %{s | pending: request}}
  defp intent(:cancel, s), do: finish(s, nil)

  defp intent({:command, {id, _} = cmd}, s) do
    ctx = %{s | owner: Proc.self()}

    pid =
      if s.timer || !s.worker do
        cancel(s)
        Proc.spawn_link(fn -> run(ctx, cmd, nil, nil) end)
      else
        Proc.send(s.worker, {:command, cmd})
        s.worker
      end

    timer = SystemsClock.send_after(Proc.self(), {pid, :timeout}, 45_000)

    {:noreply,
     Map.merge(s, %{worker: pid, timer: timer, prefetch_at: nil, prefetch_draft: nil, id: id})}
  end

  @impl true
  def handle_call({pid, :begin_act}, {pid, _}, %{worker: pid, acting: false, pending: nil} = s),
    do: {:reply, :ok, %{s | acting: true}}

  def handle_call({pid, :end_act, barrier}, {pid, _}, %{worker: pid, acting: true} = s) do
    next = %{s | acting: false, pending: nil, barrier: barrier}

    if s.pending do
      {:noreply, next} = intent(s.pending, %{next | worker: nil})
      {:reply, :stop, next}
    else
      {:reply, :continue, next}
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

  def handle_info(:beat, %{beating: _} = s), do: lost(s, :transport_error)

  def handle_info(:beat, s) do
    parent = Proc.self()
    pid = Proc.spawn_link(fn -> Proc.send(parent, {:beat, s.device.heartbeat(s.target)}) end)
    schedule()
    {:noreply, Map.put(s, :beating, pid)}
  end

  def handle_info({:beat, :ok}, s), do: {:noreply, Map.delete(s, :beating)}
  def handle_info({:beat, {:error, r}}, s), do: lost(s, r)

  def handle_info({:event, pid, event}, %{worker: pid} = s) do
    push(s, event)
    {:noreply, s}
  end

  def handle_info({:event, _, %{type: "step", receipt: %{"outcome" => "unknown"}} = event}, s) do
    push(s, event)
    lost(s, "outcome_unknown")
  end

  def handle_info({pid, :expired}, %{worker: pid} = s),
    do: {:noreply, %{s | prefetch_draft: nil}}

  def handle_info({:EXIT, pid, _}, %{worker: pid, timer: nil} = s),
    do: {:noreply, %{s | worker: nil, prefetch_at: nil, prefetch_draft: nil}}

  def handle_info({:EXIT, pid, _}, %{worker: pid} = s), do: finish(s, "command_failed")
  def handle_info({pid, :timeout}, %{worker: pid} = s), do: finish(s, "command_timeout")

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

  def handle_info({pid, {:error, r}}, %{worker: pid} = s), do: finish(s, code(r))
  def handle_info({pid, {:finish, code}}, %{worker: pid} = s), do: finish(s, code)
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
    result = attempt(fn -> s.handoff.delegate(s, req) end)
    Proc.send(parent, {Proc.self(), :handoff_result, result})
  end

  defp attempt(fun) do
    fun.()
  catch
    _, _ -> {:error, :failed}
  end

  defp handoff_error({:error, reason}), do: handoff_error(reason)
  defp handoff_error({:ignored, _}), do: "permission_denied"

  defp handoff_error(r) when r in [:unauthorized, :forbidden, :not_found, :operator_group],
    do: "permission_denied"

  defp handoff_error(_), do: "transport_error"

  defp schedule, do: SystemsClock.send_after(Proc.self(), :beat, 2500)

  defp cancel(s) do
    SystemsClock.cancel_timer(s.timer)
    if s.worker, do: Proc.exit(s.worker, :kill)
  end

  defp code(r) when is_atom(r), do: code(Atom.to_string(r))
  defp code(r), do: if(r in @errors, do: r, else: "step_failed")

  defp lost(s, r) do
    Logger.warning("live_control.error session_id=#{s.session_id} code=#{code(r)}")

    case code(r) do
      "user_takeover" -> status(s, "paused_user_takeover")
      c -> push(s, P.error(c))
    end

    {:stop, :normal, %{s | acting: false, pending: nil}}
  end

  defp finish(%{acting: true} = s, c) when c in ~w(command_failed command_timeout step_failed),
    do: lost(s, "outcome_unknown")

  defp finish(s, c) when c in @fatal, do: lost(s, c)

  defp finish(s, code) do
    cancel(s)
    if code == "secure_input", do: status(s, "paused_secure_input")
    if code, do: Logger.warning("live_control.error session_id=#{s.session_id} code=#{code}")
    if code, do: push(s, Map.put(P.error(code), :command_id, s.id))
    unless code == "secure_input", do: status(s, "idle")
    {:noreply, %{s | worker: nil, timer: nil, acting: false, pending: nil}}
  end

  defp push(s, event), do: Proc.send(s.owner, {:event, Proc.self(), event})
  defp emit(s, type, attrs), do: push(s, P.event(type, attrs))
  defp status(s, state, n \\ 0), do: emit(s, "status", %{state: state, step: n, detail: nil})

  defp normalize_draft(nil), do: nil

  defp normalize_draft(text) do
    text
    |> String.downcase()
    |> String.replace(~r/^[\s.,!?;:。，！？；：、…]+|[\s.,!?;:。，！？；：、…]+$/u, "")
    |> String.replace(~r/\s+/u, " ")
    |> case do
      "" -> nil
      norm -> norm
    end
  end

  defp start_prefetch(s, hint) do
    ctx = Map.merge(s, %{owner: Proc.self(), prefetch_draft: nil})
    at = now()
    worker = Proc.spawn_link(fn -> prefetch_frame(ctx, hint) end)
    Map.merge(s, %{worker: worker, prefetch_at: at, prefetch_draft: hint && hint.norm})
  end

  defp prefetch_frame(s, hint) do
    case observe(s, s.barrier) do
      {:error, c} when c in @fatal ->
        Proc.send(s.owner, {Proc.self(), {:error, c}})

      {:ok, f} = frame ->
        deadline = now() + 3000

        SystemsClock.vreceive do
          {:command, cmd} -> run(s, cmd, frame, nil)
        after
          0 -> await_command(s, frame, if(hint, do: speculate(s, hint, f)), deadline)
        end

      _ ->
        await_command(s, nil, nil, now())
    end
  end

  defp speculate(s, %{text: draft, norm: norm}, f) do
    Proc.trap_exit(true)
    parent = Proc.self()

    pid =
      Proc.spawn_link(fn ->
        ctx = Map.merge(s, %{stuck: 0, last: :erlang.phash2(f["jpeg_base64"]), step: 1})

        result = attempt(fn -> infer(ctx, draft, f, []) end)
        Proc.send(parent, {:spec_done, Proc.self(), result})
      end)

    %{norm: norm, result: pid}
  end

  defp discard(%{result: pid}) when is_pid(pid) do
    Proc.exit(pid, :kill)
    Proc.unlink(pid)
  end

  defp discard(_), do: :ok

  defp await_command(s, frame, spec, deadline) do
    SystemsClock.vreceive do
      {:spec_done, pid, result} when spec.result == pid ->
        ready = if prediction(result), do: %{spec | result: result}
        await_command(s, frame, ready, deadline)

      {:EXIT, pid, _} when spec.result == pid ->
        await_command(s, frame, nil, deadline)

      {:EXIT, pid, _} when pid == s.owner ->
        discard(spec)

      {:command, {_, text} = cmd} ->
        fresh = now() < deadline

        if fresh && spec && normalize_draft(text) == spec.norm do
          run(s, cmd, frame, spec.result)
        else
          discard(spec)
          run(s, cmd, if(fresh, do: frame), nil)
        end
    after
      max(0, deadline - now()) ->
        discard(spec)
        Proc.send(s.owner, {Proc.self(), :expired})

        SystemsRuntime.Proc.receive do
          {:command, cmd} -> run(s, cmd, nil, nil)
          {:EXIT, pid, _} when pid == s.owner -> :ok
        end
    end
  end

  defp confirmed(s, pid) when is_pid(pid) do
    SystemsRuntime.Proc.receive do
      {:spec_done, ^pid, result} ->
        confirmed(s, result)

      {:EXIT, ^pid, _} ->
        confirmed(s, nil)

      {:EXIT, owner, _} when owner == s.owner ->
        Proc.exit(pid, :kill)
        exit(:normal)
    end
  end

  defp confirmed(s, result) do
    # Only speculation traps exits. Restore the session link before any device input.
    if Proc.trap_exit(false) and not Proc.alive?(s.owner), do: exit(:normal)
    prediction(result)
  end

  defp prediction({:ok, _, _, _, _} = result), do: result
  defp prediction(_), do: nil

  defp infer(ctx, text, f, history) do
    start = now()

    history = history |> Enum.take(-6) |> Enum.map(&Map.delete(&1, :step))

    with {:ok, a, meta} <- ctx.model.next_action(ctx, text, f, history),
         space = meta[:coord_space] || ctx.model.coord_space(ctx),
         {:ok, a} <- P.project(a, space, f) do
      {:ok, a, meta, space, meta[:model_ms] || meta[:elapsed_ms] || now() - start}
    end
  end

  defp run(s, {id, text}, frame, spec) do
    ctx = Map.merge(s, %{id: id, text: text, history: [], step: 0, rejected: 0, stuck: 0})
    result = attempt(fn -> loop(ctx, s.barrier, frame, spec) end)
    Proc.send(s.owner, {Proc.self(), result})
  end

  defp observe(s, opts) do
    case s.device.frame_req(s.target, Map.put(opts, :crop, s.crop)) do
      {:ok, f} -> validate(f, opts) || {:error, "invalid_frame"}
      {:error, r} -> {:error, code(r)}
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

  defp loop(s, opts, frame, spec \\ nil)
  defp loop(%{step: 12}, _, _, _), do: {:finish, "max_steps"}
  defp loop(%{rejected: 3}, _, _, _), do: {:finish, "too_many_rejections"}

  defp loop(s, opts, frame, spec) do
    start = now()
    status(s, "observing", s.step + 1)
    observing = now()

    with {:ok, f} <- frame || observe(s, opts),
         observe_ms = if(frame, do: 0, else: now() - observing),
         # Only a model selection hint. A collision can switch to Terra early.
         hash = :erlang.phash2(f["jpeg_base64"]),
         stuck = if(hash == s[:last], do: s.stuck + 1, else: 0),
         ctx = Map.merge(s, %{stuck: stuck, last: hash, step: s.step + 1}),
         model_ctx = Map.delete(ctx, :typed_inputs),
         predicted = confirmed(s, spec),
         {:ok, a, meta, space, model_ms} <- predicted || infer(model_ctx, s.text, f, s.history) do
      cached = if s.step == 0, do: "prefetch", else: "piggyback"

      timing = %{
        start: start,
        provider: meta[:provider],
        model: meta[:model] || s.model.model_id(model_ctx),
        coord_space: space,
        fallback: meta[:fallback] == true,
        frame_source: if(frame, do: cached, else: "fetch"),
        observe_ms: observe_ms,
        speculated: predicted != nil,
        ttft_ms: meta[:ttft_ms],
        model_ms: model_ms,
        act_ms: nil
      }

      next(Map.put(ctx, :fallback, meta[:fallback]), a, f, timing, opts)
    end
  end

  defp next(s, %{"type" => "done", "say" => say} = a, _, timing, _) do
    step(s, a, timing, nil, nil)
    emit(s, "say", %{command_id: s.id, text: say})
    emit(s, "done", %{command_id: s.id, say: say, steps: s.step - 1})
    {:finish, nil}
  end

  defp next(s, %{"type" => "handoff"} = a, _, timing, _) do
    step(s, a, timing, nil, nil)

    {:handoff,
     %{
       command_id: s.id,
       text: s.text,
       reason: a["reason"],
       summary: a["summary"],
       step: s.step,
       typed_inputs: s[:typed_inputs] || [],
       confirmed_steps: Enum.map(s.history, &Map.take(&1, [:step, :action, :outcome]))
     }}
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
      {:finish, "bounds"}
    end
  end

  defp next(s, a, f, timing, opts) do
    gate = {Proc.self(), :begin_act}
    if Server.call(s.owner, gate, :infinity) == :ok, do: act(s, a, f, timing, opts)
  end

  defp act(s, a, f, timing, opts) do
    status(s, "acting", s.step)
    id = Proc.uuid()

    payload = %{
      action_id: id,
      action: a,
      return_frame_after_ms: 80,
      expected_frame_seq: f["frame_seq"],
      expected_geom_gen: f["geom_gen"],
      anchor_window_id: get_in(f, ["active_window", "window_id"])
    }

    sent = now()

    receipt =
      case s.device.act(s.target, payload) do
        {:ok, %{"action_id" => ^id} = r} -> r
        {:error, r} -> failure(id, code(r), sent)
        _ -> failure(id, "transport_error", sent)
      end

    timing = %{timing | act_ms: now() - sent}
    fields = ~w(action_id outcome reason post_action_ts_ms elapsed_ms snapped_ax cursor_pt)
    step(s, a, timing, id, Map.new(fields, &{&1, receipt[&1]}))

    case receipt do
      %{"outcome" => "posted", "post_action_ts_ms" => ts} when is_number(ts) ->
        input = a["text"] || a["url"] || a["name"]
        inputs = s[:typed_inputs] || []
        s = if input in [nil, ""], do: s, else: Map.put(s, :typed_inputs, [input | inputs])
        history = s.history ++ [%{step: s.step, action: a["type"], outcome: "posted"}]
        barrier = %{min_capture_ts_ms: ts, min_frame_seq: f["frame_seq"] + 1}

        case validate(receipt["next_frame"], barrier) do
          {:error, _} = error ->
            error

          next ->
            with :continue <- end_act(s, barrier) do
              loop(%{s | history: history, rejected: 0}, barrier, next)
            end
        end

      %{"outcome" => "rejected", "reason" => r} when r in @fatal or r == "secure_input" ->
        {:error, r}

      %{"outcome" => "rejected", "reason" => r} when r in ["stale_target", "geom_changed"] ->
        opts = if r == "geom_changed", do: Map.delete(opts, :zoom_rect), else: opts
        with :continue <- end_act(s, %{}), do: loop(%{s | rejected: s.rejected + 1}, opts, nil)

      %{"outcome" => "rejected", "reason" => r} ->
        with :continue <- end_act(s, %{}), do: {:error, r}

      _ ->
        {:error, "outcome_unknown"}
    end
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

    Logger.info(fn ->
      "live_control.step session_id=#{s.session_id} step=#{s.step} action=#{type} " <>
        "provider=#{timing.provider} mac_act_ms=#{inspect(if is_number(mac), do: mac)} " <>
        "outcome=#{if outcome in ~w(posted rejected unknown), do: outcome} " <>
        "reason=#{if reason in @reasons, do: reason} " <>
        Enum.map_join(metrics, " ", fn {k, v} -> "#{k}=#{v || inspect(v)}" end)
    end)

    unless type in ~w(done handoff) do
      action = Map.drop(a, ~w(text name url key))
      event = %{command_id: s.id, step: s.step, action_id: id, action: action, receipt: receipt}
      emit(s, "step", Map.merge(event, metrics))
    end
  end

  defp now, do: SystemsClock.monotonic_time(:millisecond)
end
