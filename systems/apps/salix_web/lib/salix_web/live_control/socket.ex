defmodule SalixWeb.LiveControl.Socket do
  @behaviour WebSock
  alias SalixAgent.StandingMemoryPort
  alias SalixMeetNative.ASR
  alias SalixStore.StandingMemoryPolicy
  alias SalixVoice.LiveControl.{Session, Supervisor, Protocol}
  alias SalixWeb.LiveControl.{AdapterB, DeviceAdapter}
  alias SystemsRuntime.{Proc, Registry}
  require Logger
  require SystemsClock

  @audio_registry SalixWeb.LiveControl.AudioRegistry
  @max_audio_sockets 2
  @max_audio_frame_bytes 16_384
  @max_audio_bytes 10 * 60 * 32_000
  @standby_ms 10_000
  @seal_timeout_ms 15_000

  @impl true
  def init(s) do
    :ok = :pg.join(SalixVoice.PG, {:live_control_group, s.group_id}, Proc.self())
    :ok = :pg.join(SalixVoice.PG, {:voice_key, s.key_id}, Proc.self())
    {:ok, Map.merge(s, %{pid: nil, expiry: nil, audio: nil})}
  end

  @impl true
  def handle_in({json, [opcode: :text]}, s) do
    with {:ok, m} <- Protocol.client(json), do: input(m["type"], m, s), else: (_ -> invalid(s))
  end

  def handle_in({pcm, [opcode: :binary]}, %{audio: %{} = a} = s)
      when byte_size(pcm) <= @max_audio_frame_bytes and rem(byte_size(pcm), 2) == 0 do
    bytes = a.bytes + byte_size(pcm)

    if bytes > @max_audio_bytes do
      ev =
        if a.active, do: err(a.active.cmd_id, "audio_limit"), else: Protocol.error("audio_limit")

      {:stop, :normal, 4009, [{:text, Jason.encode!(ev)}], stop_audio(s)}
    else
      if a.active && pcm != <<>>, do: ASR.Segment.audio(a.active.seg, pcm)
      {:ok, %{s | audio: %{a | bytes: bytes}}}
    end
  end

  def handle_in(_, s), do: {:stop, :normal, 1003, s}

  defp input("session.start", m, %{pid: nil} = s), do: start(s, m)
  defp input("session.stop", _, s), do: {:stop, :normal, s}
  defp input("ping", _, s), do: reply(s, Protocol.event("pong"))

  defp input("frame.prefetch", m, s) when is_pid(s.pid) do
    Session.prefetch(s.pid, m["draft"])
    {:ok, s}
  end

  defp input("user.cancel", m, s) when is_pid(s.pid) do
    cid = m["command_id"]
    Session.cancel_command(s.pid, cid)
    {:ok, cancel_audio(s, cid)}
  end

  defp input("user.command", m, s) when is_pid(s.pid) do
    Session.command(s.pid, m["command_id"], m["text"])
    {:ok, s}
  end

  defp input("audio.begin", %{"command_id" => cid}, %{pid: pid, audio: %{} = a} = s)
       when is_pid(pid) do
    a = drop_slot(a, :active)
    a = if match?(%{cmd_id: ^cid}, a.sealed), do: drop_slot(a, :sealed), else: a
    {seg, a, hit?} = take_standby(a)
    Session.prefetch(pid, nil)

    active = %{
      seg: seg,
      cmd_id: cid,
      last: nil,
      started_at: now_ms(),
      first_interim_at: nil,
      interim_count: 0,
      standby_hit: hit?
    }

    {:ok, %{s | audio: %{a | active: active, standby_rotations: 0}}}
  end

  defp input("audio.end", %{"command_id" => cid}, %{pid: pid, audio: %{} = a} = s)
       when is_pid(pid) do
    case a.active do
      %{seg: seg, cmd_id: ^cid} = active ->
        old = a.sealed && err(a.sealed.cmd_id, "superseded")
        if a.sealed, do: log_asr(a.sealed, "superseded", nil)
        a = drop_slot(a, :sealed)
        ASR.Segment.seal(seg)
        timer = SystemsClock.start_timer(@seal_timeout_ms, Proc.self(), {:seal_timeout, seg})
        sealed = Map.merge(active, %{timer: timer, sealed_at: now_ms()})
        a = %{a | active: nil, standby_rotations: 0, sealed: sealed}
        s = %{s | audio: start_standby(a)}
        if old, do: reply(s, old), else: {:ok, s}

      _ ->
        {:ok, s}
    end
  end

  defp input("audio.cancel", m, %{pid: pid, audio: %{}} = s) when is_pid(pid),
    do: {:ok, cancel_audio(s, m["command_id"])}

  defp input(type, _, %{pid: pid} = s)
       when is_pid(pid) and type in ~w(audio.begin audio.end audio.cancel),
       do: reply(s, Protocol.error("audio_unavailable"))

  defp input(_, _, s), do: invalid(s)
  defp invalid(s), do: reply(s, Protocol.error("invalid_frame"))

  defp start(s, m) do
    with {:ok, key} <-
           Salix.Control.GroupApiKeys.current_voice_key(s.group_id, s.tenant_id, s.key_id),
         {:ok, %{"router_agent_id" => agent} = group} when is_binary(agent) <-
           Salix.Control.Groups.get(s.group_id, s.tenant_id),
         false <- group["operator"] == true,
         {:ok, audio} <- init_audio(s, m["audio"], key) do
      args = %{
        owner: Proc.self(),
        agent_id: agent,
        device_id: m["device_id"],
        environment_id: m["environment"],
        model_override: m["model_override"],
        crop: m["crop"] || "active_window",
        model: Map.get(s, :model, AdapterB),
        device: Map.get(s, :device, DeviceAdapter),
        standing_memory: standing_memory(s, agent, key),
        handoff: Map.get(s, :handoff, SalixWeb.LiveControl.HandoffAdapter)
      }

      case Supervisor.start(Map.merge(s, args)) do
        {:ok, pid} ->
          Proc.monitor(pid)
          audio = audio && start_standby(audio)
          expiry(%{s | pid: pid, audio: audio}, key["expires_at"] && key["expires_at"] * 1000)

        _ ->
          stop_audio(%{audio: audio})
          {:stop, :normal, 4403, s}
      end
    else
      {:audio_error, code} -> reply(s, Protocol.error(code))
      _ -> {:stop, :normal, 4403, s}
    end
  end

  defp init_audio(_s, nil, _key), do: {:ok, nil}

  defp init_audio(s, %{"format" => "pcm16_16k"}, key) do
    provider = if Map.has_key?(s, :asr_provider), do: s.asr_provider, else: ASR.provider()

    with "comma_user:" <> uid when uid != "" <- key["created_by"],
         {mod, cfg} when is_atom(mod) and is_map(cfg) <- provider do
      ref = make_ref()
      {:ok, _} = Registry.register(@audio_registry, uid, ref)

      if length(Registry.lookup(@audio_registry, uid)) > @max_audio_sockets do
        Registry.unregister_match(@audio_registry, uid, ref)
        {:audio_error, "audio_limit"}
      else
        base = %{uid: uid, reg_ref: ref, provider: {mod, cfg}, bytes: 0, standby_rotations: 0}
        {:ok, Map.merge(base, %{standby: nil, active: nil, sealed: nil})}
      end
    else
      _ -> {:audio_error, "audio_unavailable"}
    end
  end

  @doc false
  def standing_memory(s, agent, key) do
    with true <- SystemsRuntime.get_env(:salix_agent, :standing_memory_enabled, true),
         "comma_user:" <> uid when uid != "" <- key["created_by"],
         ms when is_integer(ms) and ms > 0 <-
           SystemsRuntime.get_env(:salix_agent, :standing_memory_prepare_budget_ms, 40) do
      deadline = SystemsClock.monotonic_time(:millisecond) + ms
      # Dropping this alias also discards late replies from the reader.
      reply = Proc.alias()

      try do
        {:ok, pid} =
          SystemsRuntime.Task.start(fn ->
            Proc.send(reply, {reply, preferences(s.tenant_id, s.group_id, agent, uid)})
          end)

        SystemsClock.vreceive do
          {^reply, notes} ->
            if SystemsClock.monotonic_time(:millisecond) < deadline, do: notes, else: []
        after
          max(0, deadline - SystemsClock.monotonic_time(:millisecond)) ->
            Proc.exit(pid, :kill)
            []
        end
      after
        Proc.unalias(reply)
      end
    else
      _ -> []
    end
  catch
    _, _ -> []
  end

  defp preferences(tenant, group, agent, uid) do
    with {:ok, gate, %{} = memory} <-
           StandingMemoryPort.eligibility_with_memory(tenant, group, agent),
         %{eligible?: true, enabled?: true, privacy_group?: false, sole_owner_user_id: ^uid} <-
           gate,
         false <- Map.get(gate, :org_disabled?, false) do
      now = SystemsClock.timestamp(:utc_datetime_usec)

      active =
        StandingMemoryPolicy.active_statements(memory.statements, memory[:cursors], nil, 0, now)

      compact(active)
    else
      _ -> []
    end
  catch
    _, _ -> []
  end

  defp compact(active) do
    texts =
      for %{"text" => text} <- active,
          is_binary(text),
          String.valid?(text),
          trimmed = String.trim(text),
          trimmed != "",
          do: trimmed

    texts
    |> Enum.take(20)
    |> Enum.map_reduce(2048, fn text, left ->
      {String.byte_slice(text, 0, left), max(0, left - byte_size(text))}
    end)
    |> elem(0)
    |> Enum.reject(&(&1 == ""))
  end

  @impl true
  def handle_info({:event, pid, event}, %{pid: pid} = s), do: reply(s, event)
  def handle_info({:DOWN, _, :process, pid, _}, %{pid: pid} = s), do: {:stop, :normal, s}
  def handle_info({:voice_key_revoked, _}, s), do: {:stop, :normal, 4401, s}
  def handle_info({:voice_group_revoked, _}, s), do: {:stop, :normal, 4401, s}
  def handle_info({:voice_key_expiry, id, at}, %{key_id: id} = s), do: expiry(s, at)

  def handle_info({:timeout, ref, :expired}, %{expiry: ref} = s) when is_reference(ref),
    do: {:stop, :normal, 4401, s}

  def handle_info({:interim, seg, %{text: text}}, %{audio: %{} = a, pid: pid} = s)
      when is_binary(text) and is_pid(pid) do
    trimmed = String.trim(text)
    key = Enum.find([:active, :sealed], &match?(%{seg: ^seg}, a[&1]))

    if trimmed != "" and byte_size(trimmed) <= 4096 and key != nil and a[key].last != trimmed do
      if key == :active or a.active == nil, do: Session.prefetch(pid, trimmed)
      slot = a[key]
      ev = Protocol.event("transcript.partial", %{command_id: slot.cmd_id, text: trimmed})

      slot = %{
        slot
        | last: trimmed,
          first_interim_at: slot.first_interim_at || now_ms(),
          interim_count: slot.interim_count + 1
      }

      reply(%{s | audio: Map.put(a, key, slot)}, ev)
    else
      {:ok, s}
    end
  end

  def handle_info(
        {:final, seg, %{text: text}},
        %{audio: %{sealed: %{seg: seg, cmd_id: cid, timer: ref} = slot} = a, pid: pid} = s
      )
      when is_binary(text) and is_pid(pid) do
    SystemsClock.cancel_timer(ref)
    s = %{s | audio: %{a | sealed: nil}}

    case String.trim(text) do
      "" ->
        log_asr(slot, "empty_transcript", nil)
        reply(s, err(cid, "empty_transcript"))

      trimmed when byte_size(trimmed) > 4096 ->
        log_asr(slot, "too_long", nil)
        reply(s, err(cid, "asr_failed"))

      trimmed ->
        log_asr(slot, "final", trimmed)
        Session.command(pid, cid, trimmed)
        reply(s, Protocol.event("transcript.final", %{command_id: cid, text: trimmed}))
    end
  end

  def handle_info(
        {:timeout, ref, {:rotate_standby, seg}},
        %{audio: %{standby: %{seg: seg, timer: ref}} = a} = s
      ) do
    a =
      if a.standby_rotations < 2,
        do: start_standby(%{a | standby_rotations: a.standby_rotations + 1}),
        else: drop_slot(a, :standby)

    {:ok, %{s | audio: a}}
  end

  def handle_info(
        {:timeout, ref, {:seal_timeout, seg}},
        %{audio: %{sealed: %{seg: seg, cmd_id: cid, timer: ref} = slot} = a} = s
      ) do
    log_asr(slot, "seal_timeout", nil)
    reply(%{s | audio: drop_slot(a, :sealed)}, err(cid, "asr_failed"))
  end

  def handle_info({:DOWN, _, :process, seg, reason}, %{audio: %{} = a} = s) do
    case Enum.find([:standby, :active, :sealed], &match?(%{seg: ^seg}, a[&1])) do
      nil ->
        {:ok, s}

      key ->
        slot = a[key]
        SystemsClock.cancel_timer(slot[:timer])

        audio =
          if key == :active and a.standby == nil,
            do: start_standby(%{a | active: nil, standby_rotations: 0}),
            else: Map.put(a, key, nil)

        s = %{s | audio: audio}
        code = if key == :sealed and reason == :normal, do: "empty_transcript", else: "asr_failed"

        if key == :standby do
          {:ok, s}
        else
          log_asr(slot, code, nil)
          reply(s, err(slot.cmd_id, code))
        end
    end
  end

  def handle_info(_, s), do: {:ok, s}
  defp reply(s, event), do: {:push, {:text, Jason.encode!(event)}, s}
  defp err(cid, code), do: Protocol.event("transcript.error", %{command_id: cid, code: code})

  defp spawn_segment({mod, cfg}) do
    {:ok, seg} = ASR.Segment.start(provider: mod, config: cfg, interim: true)
    Proc.monitor(seg)
    seg
  end

  defp start_standby(a) do
    a = drop_slot(a, :standby)
    seg = spawn_segment(a.provider)
    timer = SystemsClock.start_timer(@standby_ms, Proc.self(), {:rotate_standby, seg})
    %{a | standby: %{seg: seg, timer: timer}}
  end

  defp take_standby(%{standby: %{seg: seg, timer: ref}} = a) do
    SystemsClock.cancel_timer(ref)
    {seg, %{a | standby: nil}, true}
  end

  defp take_standby(a), do: {spawn_segment(a.provider), a, false}

  defp log_asr(slot, outcome, trimmed) do
    now = now_ms()

    Logger.info(fn ->
      first = if t = slot[:first_interim_at], do: max(0, t - slot.started_at)
      seal = if t = slot[:sealed_at], do: max(0, now - t)
      last = slot.last
      cmp? = outcome == "final" and is_binary(trimmed) and is_binary(last)
      exact = if cmp?, do: trimmed == last

      norm =
        if cmp? do
          n = Session.normalize_draft(trimmed)
          n != nil and n == Session.normalize_draft(last)
        end

      "live_control.asr outcome=#{outcome} standby_hit=#{slot.standby_hit} " <>
        "first_interim_ms=#{inspect(first)} seal_to_final_ms=#{inspect(seal)} " <>
        "interim_count=#{slot.interim_count} exact_match=#{inspect(exact)} " <>
        "norm_match=#{inspect(norm)}"
    end)
  end

  defp now_ms, do: SystemsClock.monotonic_time(:millisecond)

  defp drop_slot(a, key) do
    if slot = a[key] do
      SystemsClock.cancel_timer(slot[:timer])
      ASR.Segment.stop(slot.seg)
    end

    Map.put(a, key, nil)
  end

  defp cancel_audio(%{audio: %{} = a} = s, cid) do
    a = if matches_cmd?(a.active, cid), do: drop_slot(a, :active), else: a
    a = if matches_cmd?(a.sealed, cid), do: drop_slot(a, :sealed), else: a

    a =
      if a.standby == nil and a.active == nil,
        do: start_standby(%{a | standby_rotations: 0}),
        else: a

    %{s | audio: a}
  end

  defp cancel_audio(s, _), do: s

  defp matches_cmd?(%{cmd_id: cid}, filter), do: filter == nil or cid == filter
  defp matches_cmd?(_, _), do: false

  defp stop_audio(%{audio: %{} = a} = s) do
    a = a |> drop_slot(:standby) |> drop_slot(:active) |> drop_slot(:sealed)
    Registry.unregister_match(@audio_registry, a.uid, a.reg_ref)
    %{s | audio: nil}
  end

  defp stop_audio(s), do: s

  defp expiry(s, at) do
    SystemsClock.cancel_timer(s.expiry)
    delay = at && at - SystemsClock.system_time(:millisecond)

    if is_integer(delay) and delay <= 0,
      do: {:stop, :normal, 4401, stop_audio(s)},
      else: {:ok, %{s | expiry: delay && SystemsClock.start_timer(delay, Proc.self(), :expired)}}
  end

  @impl true
  def terminate(_, s) do
    SystemsClock.cancel_timer(Map.get(s, :expiry))
    stop_audio(s)
    if Map.get(s, :pid), do: Session.stop(s.pid)
    :ok
  end
end
