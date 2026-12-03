defmodule SalixVoice.CallActor do
  require SystemsRuntime.Proc

  @moduledoc """
  One live voice call (docs/messaging-voice.md).

  The actor runs on the node that holds the call's media and owns:

    * the Group's call preferences (`SalixIM.VoiceConnects`): the voice, and
      whether the call speaks as the Router (never for a Signal group call);
    * the caller profile (`SalixVoice.Profile`), or for a Router call the
      Router's identity and context (`SalixVoice.RouterPersona`); preferences
      and either are decided before the model starts and waited for at most
      `profile_ms`. A Router identity read before the deadline is kept even
      when its context is late; without either the model starts with the
      platform voice and the base instructions;
    * the model session (`SalixVoice.Model`), started at admission; caller
      audio that arrives before the model reports `:started` is buffered, up
      to the newest 2 s;
    * the carrier socket, attached once (`SalixVoice.attach/3`) and monitored.
      A WebSocket carrier lost without a hangup leaves the call alive for
      `reconnect_grace_ms`; a socket that presents the call's resume token
      (`SalixVoice.resume/3`) takes it over. The socket may be on any node:
      `SalixVoice.resume/3` finds the actor through `{:call, call_id}`, and
      the actor and its model session stay where they are;
    * the call's state for the client (`listening`, `speaking`, `thinking`,
      `working`), its identity, and each delegation's progress;
    * the transcript ledger (`SalixVoice.Transcript`);
    * one call-end Router input when a greeted call ends; a Router call with
      at least two turns first archives its transcript to the Router's VFS;
    * pending delegations: each becomes Router provider input with the newest
      turns of the call, gets one quiet `thinking` progress append at 8 s and
      one spoken reassurance at 35 s while the Router has not answered with
      `voice.say`;
    * the call deadline, voice key revocation and expiry, caller number
      removal, drain, and the one-active-call-per-Group rule;
    * billing and telemetry at the end.

  `:pg` groups in `SalixVoice.PG`: `{:call, call_id}`, `:calls`,
  `{:group_call, group_id}` and, for a WebSocket call, `{:voice_key, key_id}`.
  When two calls of one Group race, the one with the later
  `{started_at_ms, call_id}` ends with reason `:busy`. A call waiting for a
  resume moves from `{:group_call, group_id}` to `{:group_call_held,
  group_id}`: the Group may start a new call, which ends the held one, and a
  resume finds the Group taken.

  The actor keeps no durable state. Messages to and from other processes are
  listed in `SalixVoice`.
  """

  use SystemsRuntime.Server, restart: :temporary

  require Logger

  alias SalixVoice.{Profile, Speech, Transcript}

  @pg SalixVoice.PG
  # The only voice settings a call keeps: what the model session needs. The
  # OpenAI key is dropped once the model has started.
  @model_setting_fields ~w(gpt_live_url gpt_live_model gpt_live_voice openai_api_key)
  @prebuffer_ms 2_000
  # The same bound as the `voice.*` tools (`SalixIM.Provider.Voice`), which check it first.
  @max_say_bytes 16_000

  @default_timers %{
    attach_twilio_ms: 20_000,
    attach_websocket_ms: 5_000,
    model_start_ms: 15_000,
    model_close_wait_ms: 3_000,
    delegation_settle_ms: 300,
    progress_thinking_ms: 8_000,
    progress_apology_ms: 35_000,
    reconnect_grace_ms: 15_000,
    notice_max_ms: 5_000,
    hangup_max_ms: 10_000,
    quiet_ms: 1_500,
    profile_ms: 2_500,
    max_call_ms: nil
  }

  # The Router's context reads stop this long before the profile deadline,
  # so the identity and what was read arrive in time.
  @persona_margin_ms 200
  # A call-end archive write waits at most this long, so a draining node
  # still sends `voice.call_ended` in time.
  @archive_wait_ms 3_000
  # Speech for the caller held while a lost WebSocket may come back.
  @max_held_speech 8
  # Finished requests a resumed socket gets again (`replay_delegations/1`).
  @replayed_finished 8
  # The most bytes of transcript a call archives.
  @max_archive_bytes 200_000
  # Delegation summaries and Task fields the client gets.
  @max_summary_bytes 280
  @max_task_field_bytes 256

  @thinking_progress "The assistant is still working on it."
  @apology "Sorry, this is taking a little longer. The assistant is still working on it."

  # Delegation rules, shared by calls that speak as the Router.
  @rules """
  Keep every reply short and natural for speech. You cannot look things up or act on your \
  own: for any request that \
  needs knowledge, tools, accounts or actions, delegate it, tell the caller briefly that \
  you are checking, and wait. Never say you do not know about something before delegating \
  the request and waiting for the result. Your own lack of knowledge is a reason to delegate, \
  not a final answer. Only report that information is unavailable if the delegation result \
  confirms it. When the caller asks you to remember something, save a preference or change \
  what you know about them, delegate it so it is saved; never only say you will remember. \
  When commentary arrives for a delegation, say it in your own words without adding facts. \
  Never invent results.\
  """

  @instructions "You are the voice of the Comma assistant on a live call. " <> @rules
  # The newest part of a Router call's transcript the call-end input carries.
  @max_transcript_bytes 12_000

  def start_link(args), do: SystemsRuntime.Server.start_link(__MODULE__, args)

  @doc "The GPT-Live session instructions every call starts with."
  def instructions, do: @instructions

  # -- Init --------------------------------------------------------------------

  @impl GenServer
  def init(args) do
    SystemsRuntime.Proc.trap_exit(true)

    timers =
      Map.merge(@default_timers, Map.new(SystemsRuntime.get_env(:salix_voice, :timers, [])))

    settings = args.settings
    max_call_ms = timers.max_call_ms || settings["max_call_seconds"] * 1000

    state = %{
      call_id: args.call_id,
      carrier: args.carrier,
      tenant_id: args.tenant_id,
      group_id: args.group_id,
      connect_id: args.connect_id,
      caller: args.caller,
      carrier_call_id: args.carrier_call_id || args.call_id,
      audio_format: args.audio_format,
      key_id: args[:key_id],
      key_name: args[:key_name],
      principal: args[:principal],
      display_name: args[:display_name],
      billing_admission: args[:billing_admission] || %{},
      model_settings: Map.take(settings, @model_setting_fields),
      sku: settings["gpt_live_model"] || "gpt-live-1",
      timers: timers,
      max_call_ms: max_call_ms,
      started_at_ms: args.started_at_ms,
      started_mono: now(),
      socket: nil,
      socket_ref: nil,
      attached_mono: nil,
      model_mod: SalixVoice.Model.impl(),
      model_pid: nil,
      model_ref: SystemsRuntime.Proc.make_ref(),
      model_started_mono: nil,
      greeted: false,
      instructions: @instructions,
      greeting: greeting(nil),
      voice: nil,
      input: [],
      router_call?: false,
      identity: nil,
      call_state: nil,
      speaking_until: nil,
      resume_token: resume_token(args.call_id),
      reconnecting?: false,
      held_speech: [],
      client_underruns: 0,
      profile_task: nil,
      model_closed?: false,
      model_closed_mono: nil,
      model_transport_lost?: false,
      model_usage: %{},
      prebuffer: :queue.new(),
      prebuffer_bytes: 0,
      ledger: Transcript.new(),
      delegations: %{},
      closing: nil,
      phase: :live,
      end_reason: nil,
      ended_mono: nil,
      pending_metering_attrs: nil,
      drain_waiters: [],
      timer_refs: %{},
      group_monitor: nil
    }

    :ok = :pg.join(@pg, {:call, state.call_id}, SystemsRuntime.Proc.self())
    :ok = :pg.join(@pg, :calls, SystemsRuntime.Proc.self())
    :ok = :pg.join(@pg, {:group_call, state.group_id}, SystemsRuntime.Proc.self())

    if state.key_id,
      do: :ok = :pg.join(@pg, {:voice_key, state.key_id}, SystemsRuntime.Proc.self())

    # A remote join reaches this node's `:pg` asynchronously, so a call of the
    # same Group admitted on another node at about the same time (or seen
    # after a partition heals) may be missing from the members read here. The
    # monitor reports such a later join, and the busy probe runs then.
    {group_monitor, members} = :pg.monitor(@pg, {:group_call, state.group_id})
    state = %{state | group_monitor: group_monitor}
    probe_busy(state, members)

    attach_ms =
      if state.carrier == :twilio, do: timers.attach_twilio_ms, else: timers.attach_websocket_ms

    state =
      state
      |> schedule(:attach, attach_ms, :attach_timeout)
      |> schedule(:max_call, max_call_ms, :max_duration)
      |> schedule_expiry(args[:key_expires_at])

    {:ok, state, {:continue, :start_profile}}
  end

  @impl GenServer
  def handle_continue(:start_profile, state) do
    preferences =
      SystemsRuntime.get_env(:salix_voice, :preferences_mod, SalixIM.VoiceConnects)

    persona = SystemsRuntime.get_env(:salix_voice, :persona_mod, SalixVoice.RouterPersona)
    profile = SystemsRuntime.get_env(:salix_voice, :profile_mod, Profile)
    actor = SystemsRuntime.Proc.self()
    group_id = state.group_id
    connect_id = state.connect_id
    one_to_one? = one_to_one?(state)
    deadline_ms = SystemsClock.monotonic_time(:millisecond) + state.timers.profile_ms
    # A short profile budget keeps most of it for the reads.
    persona_deadline_ms =
      deadline_ms - min(@persona_margin_ms, div(state.timers.profile_ms, 5))

    # The preferences are read within the profile deadline too. They reach
    # the actor before the task's result, so the voice is set by then.
    resolve = fn ->
      prefs = preferences.voice_preferences(group_id, connect_id)
      SystemsRuntime.Proc.send(actor, {:call_preferences, prefs})

      if prefs["router_calls"] != false and one_to_one? do
        {:persona,
         persona.resolve(group_id,
           deadline_ms: persona_deadline_ms,
           on_identity: &SystemsRuntime.Proc.send(actor, {:router_identity, &1})
         )}
      else
        profile.resolve(group_id, deadline_ms)
      end
    end

    task = SystemsRuntime.TaskSupervisor.async_nolink(SalixVoice.TaskSupervisor, resolve)

    state
    |> Map.put(:profile_task, {task, now()})
    |> schedule(:profile, state.timers.profile_ms, :profile_deadline)
    |> noreply()
  catch
    # The task supervisor is gone: the node is shutting down.
    :exit, _reason -> state |> start_model() |> noreply()
  end

  def handle_continue({:end, reason}, state), do: state |> end_call(reason) |> noreply()

  defp start_model(%{phase: :live, model_pid: nil} = state) do
    opts = %{
      owner: SystemsRuntime.Proc.self(),
      ref: state.model_ref,
      audio_format: state.audio_format,
      instructions: state.instructions,
      settings: state.model_settings,
      voice: state.voice,
      input: state.input ++ [%{"role" => "developer", "text" => state.greeting}]
    }

    state = %{state | model_settings: nil}

    result =
      with {:ok, admission} <- SalixVoice.authorize_decision(state),
           {:ok, pid} <- safe_start_model(state.model_mod, opts) do
        {:ok, pid, admission}
      end

    case result do
      {:ok, pid, admission} ->
        schedule(
          %{
            state
            | model_pid: pid,
              billing_admission: Map.merge(state.billing_admission || %{}, admission)
          },
          :model_start,
          state.timers.model_start_ms,
          :model_start_timeout
        )

      {:error, %{"error_class" => "billing_unavailable"}} ->
        end_call(state, :billing_unavailable)

      {:error, reason} ->
        Logger.warning("voice model start failed call=#{state.call_id} reason=#{inspect(reason)}")
        end_call(state, :model_error)
    end
  end

  defp start_model(state), do: state

  # The profile decides the instructions and greeting once; the model starts
  # after it, with or without a profile.
  defp profile_done(%{profile_task: {_task, started}} = state, result) do
    {outcome, state} = apply_profile(state, result)
    SalixVoice.Telemetry.profile_stop(now() - started, outcome)

    # A socket attached before the profile decided got no name: the call
    # speaks as Comma.
    if state.identity == nil, do: to_socket(state, {:voice_call, :identity, "Comma", false})
    %{state | profile_task: nil} |> cancel(:profile) |> start_model()
  end

  defp apply_profile(state, {:ok, %{lines: lines, language: language}}) when is_list(lines) do
    state = %{state | greeting: greeting(language)}

    case Profile.block(lines) do
      nil -> {"empty", state}
      block -> {"ok", %{state | instructions: @instructions <> "\n\n" <> block}}
    end
  end

  defp apply_profile(state, {:persona, {:ok, persona}}), do: {"persona", speak_as(state, persona)}

  # The Router's identity arrived, its context did not in time.
  defp apply_profile(state, {:persona_partial, persona}),
    do: {"persona_partial", speak_as(state, persona)}

  # Once the client was told the Router's name, the call speaks as the
  # Router even when reading its context then failed.
  defp apply_profile(%{identity: %{} = persona} = state, _failed),
    do: {"persona_partial", speak_as(state, persona)}

  defp apply_profile(state, {:persona, {:error, code}}), do: {code, state}
  defp apply_profile(state, {:error, code}), do: {code, state}
  defp apply_profile(state, _result), do: {"error", state}

  defp speak_as(state, persona) do
    instructions = SalixVoice.RouterPersona.instructions(persona, @rules)

    %{
      set_identity(state, persona)
      | instructions: instructions,
        greeting: SalixVoice.RouterPersona.greeting(persona),
        input: SalixVoice.RouterPersona.fit_history(instructions, Map.get(persona, :input, [])),
        router_call?: true
    }
  end

  # The client shows the Router's name as soon as it is known.
  defp set_identity(%{identity: %{name: name}} = state, %{name: name} = persona),
    do: %{state | identity: persona}

  defp set_identity(state, persona) do
    to_socket(state, {:voice_call, :identity, persona.name, true})
    %{state | identity: persona}
  end

  # Only a call its caller alone hears speaks as the Router. A Signal group
  # call mixes every member of the group into one stream.
  defp one_to_one?(%{caller: %{"kind" => "signal_group"}}), do: false
  defp one_to_one?(_state), do: true

  defp stop_profile(%{profile_task: {task, _started}} = state) do
    SystemsRuntime.Task.shutdown(task, :brutal_kill)
    %{state | profile_task: nil}
  end

  defp stop_profile(state), do: state

  defp greeting(language) do
    "Greet the caller now in #{Profile.language_name(language)}. Introduce yourself as Comma " <>
      "and ask how you can help. Then pause and listen."
  end

  defp safe_start_model(mod, opts) do
    mod.start_link(opts)
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # -- Calls -------------------------------------------------------------------

  @impl GenServer
  def handle_call({:attach, socket, opts}, _from, state) do
    expected = opts[:carrier_call_id]

    cond do
      state.phase != :live ->
        {:reply, {:error, :call_ended}, state}

      state.socket != nil ->
        {:reply, {:error, :already_attached}, state}

      state.carrier == :twilio and opts[:via] != :token ->
        {:reply, {:error, :token_required}, state}

      # A Twilio stream must name the admitted CallSid; a missing one fails
      # closed like a wrong one.
      (state.carrier == :twilio or expected != nil) and expected != state.carrier_call_id ->
        {:reply, {:error, :carrier_call_mismatch}, state}

      true ->
        state =
          %{
            state
            | socket: socket,
              socket_ref: SystemsRuntime.Proc.monitor(socket),
              attached_mono: now()
          }
          |> cancel(:attach)
          |> maybe_greet()

        reply = {:ok, SystemsRuntime.Proc.self(), call_info(state)}
        {:reply, reply, state |> Map.put(:call_state, nil) |> refresh_call_state()}
    end
  end

  # A new socket takes over the call with its resume token: after a lost
  # WebSocket within `reconnect_grace_ms`, or from a socket the call still
  # believes is attached (the old one is told it was replaced). The token
  # proves the socket's client started this call; the Group and voice key the
  # new socket authenticated must be the call's own.
  def handle_call({:resume, socket, token, opts}, _from, state) do
    cond do
      state.phase != :live or state.carrier != :websocket or state.closing != nil ->
        {:reply, {:error, :resume_expired}, state}

      not resume_token?(state, token) or opts[:group_id] != state.group_id or
        opts[:key_id] != state.key_id or opts[:audio_format] != state.audio_format ->
        {:reply, {:error, :resume_expired}, state}

      # The Group started another call meanwhile: this one is over.
      state.reconnecting? and group_taken?(state) ->
        state |> end_call(:busy) |> reply({:error, :resume_expired})

      true ->
        state = if state.reconnecting?, do: hold_group(state, false), else: state

        if state.socket_ref, do: SystemsRuntime.Proc.demonitor(state.socket_ref, [:flush])

        if SystemsRuntime.Proc.is_process(state.socket) and state.socket != socket,
          do: SystemsRuntime.Proc.send(state.socket, {:voice_call, :replaced})

        Logger.info("voice call resumed call=#{state.call_id}")

        state =
          %{
            state
            | socket: socket,
              socket_ref: SystemsRuntime.Proc.monitor(socket),
              reconnecting?: false
          }
          |> cancel(:reconnect)
          |> maybe_greet()

        reply = {:ok, SystemsRuntime.Proc.self(), Map.put(call_info(state), :resumed, true)}

        state =
          state
          |> release_held_speech()
          |> replay_delegations()
          |> Map.put(:call_state, nil)
          |> refresh_call_state()

        {:reply, reply, state}
    end
  end

  def handle_call(:info, _from, state), do: {:reply, {:ok, call_info(state)}, state}

  def handle_call({:voice_provider, op, request}, _from, state) when is_map(request) do
    cond do
      request["group_id"] != state.group_id or request["connect_id"] != state.connect_id ->
        {:reply, {:error, :forbidden}, state}

      state.phase != :live or state.model_pid == nil ->
        {:reply, {:error, :voice_call_ended}, state}

      true ->
        case provider_op(op, request, state) do
          {:ok, reply, state} -> {:reply, {:ok, reply}, state}
          {:ok, reply, state, continue} -> {:reply, {:ok, reply}, state, continue}
          {:error, reason} -> {:reply, {:error, reason}, state}
        end
    end
  end

  def handle_call({:voice_provider, _op, _request}, _from, state),
    do: {:reply, {:error, {:bad_request, "request must be a map"}}, state}

  # A `voice.say` that names a Worker Task for a pending request confirms the
  # Task started: the request is handed to the Task (`progress`) and no
  # longer waits for an answer. A `voice.say` with that Task for a request
  # handed to it reports the result: every request handed to the Task is
  # `done`. Any other `voice.say` answers its request.
  defp provider_op(:say, request, state) do
    with {:ok, text} <- required_text(request["text"]),
         {:ok, delegation_id} <- resolve_delegation(state, request) do
      chunks = Speech.chunks(text)
      state = Enum.reduce(chunks, state, &say_for_caller(&2, :commentary, delegation_id, &1))
      task = task_fields(request)

      state =
        case {state.delegations[delegation_id], task} do
          {%{status: :pending}, %{task_id: _}} -> hand_off(state, delegation_id, task, text)
          {%{status: :task}, %{task_id: task_id}} -> finish_task(state, task_id, text)
          _ -> state |> put_task(delegation_id, task) |> answer_delegation(delegation_id, text)
        end

      {:ok, %{"delivered" => true, "chunks" => length(chunks), "delegation_id" => delegation_id},
       state}
    end
  end

  defp provider_op(:note, request, state) do
    with {:ok, text} <- required_text(request["text"]),
         {:ok, delegation_id} <- resolve_delegation(state, request) do
      chunks = Speech.chunks(text)
      Enum.each(chunks, &append(state, :thinking, delegation_id, &1))

      state =
        state
        |> put_task(delegation_id, task_fields(request))
        |> delegation_progress(delegation_id, text)

      {:ok, %{"delivered" => true, "chunks" => length(chunks)}, state}
    end
  end

  defp provider_op(:hang_up, request, state) do
    with {:ok, text} <- optional_text(request["text"]),
         {:ok, delegation_id} <- resolve_delegation(state, request) do
      case text do
        nil ->
          {:ok, %{"ending" => true}, state, {:continue, {:end, :agent_hangup}}}

        text ->
          chunks = Speech.chunks(text)
          Enum.each(chunks, &append(state, :commentary, delegation_id, &1))

          state =
            state
            |> answer_delegation(delegation_id, text)
            |> start_closing(:agent_hangup, state.timers.hangup_max_ms)

          {:ok, %{"ending" => true, "chunks" => length(chunks)}, state}
      end
    end
  end

  defp provider_op(_op, _request, _state), do: {:error, {:bad_request, "unknown voice operation"}}

  defp required_text(text) when is_binary(text) do
    case String.trim(text) do
      "" -> {:error, {:bad_request, "text is required"}}
      text when byte_size(text) > @max_say_bytes -> {:error, {:bad_request, "text is too long"}}
      text -> {:ok, text}
    end
  end

  defp required_text(_text), do: {:error, {:bad_request, "text is required"}}

  defp optional_text(nil), do: {:ok, nil}

  defp optional_text(text) when is_binary(text) do
    if String.trim(text) == "", do: {:ok, nil}, else: required_text(text)
  end

  defp optional_text(_text), do: {:error, {:bad_request, "text must be a string"}}

  # The request of the current turn (explicit, or implicit from the Router's
  # current source) is used while it is pending, whatever Task is named.
  # Otherwise a named Task finds a request handed to it, else the speech
  # belongs to no request. An explicit delegation must belong to this call.
  # Without a Task or delegation, the oldest unanswered delegation is used,
  # else none (general session context).
  defp resolve_delegation(state, request) do
    id = request["delegation_id"]
    id = if is_binary(id) and id != "", do: id
    task_id = task_field(request["task_id"])
    implicit? = request["delegation_implicit"] == true

    cond do
      id != nil and not Map.has_key?(state.delegations, id) and
          (not implicit? or task_id == nil) ->
        {:error, {:bad_request, "unknown delegation_id"}}

      id != nil and match?(%{status: :pending}, state.delegations[id]) ->
        {:ok, id}

      task_id != nil ->
        {:ok, task_delegation(state, task_id)}

      id != nil ->
        {:ok, id}

      true ->
        {:ok, oldest_pending(state)}
    end
  end

  defp task_delegation(state, task_id) do
    state.delegations
    |> Enum.filter(fn {_id, delegation} ->
      delegation.status == :task and delegation[:task_id] == task_id
    end)
    |> Enum.min_by(fn {_id, delegation} -> delegation.created_mono end, fn -> nil end)
    |> case do
      {id, _delegation} -> id
      nil -> nil
    end
  end

  defp oldest_pending(state) do
    state.delegations
    |> Enum.filter(fn {_id, delegation} -> delegation.status == :pending end)
    |> Enum.min_by(fn {_id, delegation} -> delegation.created_mono end, fn -> nil end)
    |> case do
      {id, _delegation} -> id
      nil -> nil
    end
  end

  # -- Carrier and model messages ---------------------------------------------

  @impl GenServer
  def handle_info({:voice_carrier, :audio, audio}, state) when is_binary(audio) do
    cond do
      state.phase != :live -> {:noreply, state}
      state.model_started_mono -> model_send_audio(state, audio) |> noreply()
      true -> {:noreply, prebuffer(state, audio)}
    end
  end

  def handle_info({:voice_carrier, :hangup, _reason}, state),
    do: state |> end_call(:caller_hangup) |> noreply()

  # A WebSocket's hangup counts only from the socket attached now: a socket
  # replaced by a resumed one no longer speaks for the call.
  def handle_info({:voice_carrier, :hangup, _reason, socket}, %{socket: socket} = state)
      when SystemsRuntime.Proc.is_process(socket),
      do: state |> end_call(:caller_hangup) |> noreply()

  def handle_info({:voice_carrier, :hangup, _reason, _socket}, state), do: noreply(state)

  # Client playback reports. `underruns` is the call's running count, so the
  # metric gets what is new since the last report (a client that restarted
  # its count, after a resume, reports from zero).
  def handle_info({:voice_carrier, :metrics, metrics, transport}, state) when is_map(metrics) do
    reported = metrics[:underruns]

    {metrics, state} =
      if is_integer(reported) and reported >= 0 do
        prev = state.client_underruns
        delta = if reported >= prev, do: reported - prev, else: reported
        {Map.put(metrics, :underruns, delta), %{state | client_underruns: reported}}
      else
        {Map.delete(metrics, :underruns), state}
      end

    SalixVoice.Telemetry.client_metrics(metrics, transport)

    if Map.get(metrics, :underruns, 0) > 0,
      do:
        Logger.info(
          "voice client metrics call=#{state.call_id} " <>
            Enum.map_join(Enum.sort(metrics), " ", fn {key, value} -> "#{key}=#{value}" end)
        )

    noreply(state)
  end

  # The attached socket closed without a hangup: the client may come back. A
  # socket replaced by a resumed one no longer speaks for the call.
  def handle_info({:voice_carrier, :disconnected, socket}, %{socket: socket} = state)
      when SystemsRuntime.Proc.is_process(socket),
      do: state |> lose_socket(:caller_hangup) |> noreply()

  def handle_info({:voice_carrier, :disconnected, _socket}, state), do: noreply(state)

  def handle_info({:voice_carrier, _kind, _value}, state), do: {:noreply, state}

  def handle_info({:voice_model, ref, event}, %{model_ref: ref} = state),
    do: state |> model_event(event) |> noreply()

  def handle_info({:voice_model, _ref, _event}, state), do: {:noreply, state}

  def handle_info({:flush_delegation, id}, state), do: state |> flush_delegation(id) |> noreply()

  def handle_info({:delegation_enqueued, id, result}, state),
    do: state |> delegation_enqueued(id, result) |> noreply()

  def handle_info({:progress, id, stage}, state), do: state |> progress(id, stage) |> noreply()

  def handle_info({:voice_busy_probe, pid, their_key}, state) do
    cond do
      state.phase != :live ->
        {:noreply, state}

      state.reconnecting? ->
        state |> end_call(:busy) |> noreply()

      busy_key(state) > their_key ->
        state |> end_call(:busy) |> noreply()

      true ->
        SystemsRuntime.Proc.send(
          pid,
          {:voice_busy_probe_reply, SystemsRuntime.Proc.self(), busy_key(state)}
        )

        {:noreply, state}
    end
  end

  # A new call of the Group while this one waits for a resume ends this one:
  # its caller dialed again.
  def handle_info(
        {ref, :join, _group, _pids},
        %{group_monitor: ref, reconnecting?: true} = state
      ),
      do: state |> end_call(:busy) |> noreply()

  def handle_info({ref, :join, _group, pids}, %{group_monitor: ref} = state) do
    if state.phase == :live, do: probe_busy(state, pids)
    {:noreply, state}
  end

  def handle_info({ref, :leave, _group, _pids}, %{group_monitor: ref} = state),
    do: {:noreply, state}

  def handle_info({:voice_busy_probe_reply, _pid, their_key}, state) do
    if state.phase == :live and busy_key(state) > their_key,
      do: state |> end_call(:busy) |> noreply(),
      else: {:noreply, state}
  end

  def handle_info({:voice_key_revoked, key_id}, %{key_id: key_id} = state)
      when is_binary(key_id),
      do: state |> notice_then_end(:revoked, revoked_notice()) |> noreply()

  def handle_info({:voice_key_revoked, _key_id}, state), do: {:noreply, state}

  # A changed key expiry replaces the admission timer; nil clears it, and a
  # past instant ends the call as revoked at once.
  def handle_info(
        {:voice_key_expiry, key_id, expires_at},
        %{key_id: key_id, phase: :live} = state
      )
      when is_binary(key_id),
      do: state |> cancel(:key_expiry) |> schedule_expiry(expires_at) |> noreply()

  def handle_info({:voice_key_expiry, _key_id, _expires_at}, state), do: {:noreply, state}

  def handle_info({:voice_group_revoked, group_id}, %{group_id: group_id} = state),
    do: state |> notice_then_end(:revoked, revoked_notice()) |> noreply()

  def handle_info({:voice_group_revoked, _group_id}, state), do: {:noreply, state}

  # A caller number removed from the Group's voice connect ends that number's
  # phone call; a Signal binding removed from the Group's Signal connect ends
  # that peer's Signal call.
  def handle_info(
        {:voice_caller_revoked, group_id, value},
        %{group_id: group_id, caller: %{"kind" => kind, "value" => value}} = state
      )
      when kind in ["e164", "signal"],
      do: state |> notice_then_end(:revoked, revoked_notice()) |> noreply()

  def handle_info({:voice_caller_revoked, _group_id, _e164}, state), do: {:noreply, state}

  # The carrier side gave up before any socket attached (the stream closed
  # before `start`, or the carrier reports the call finished). An attached
  # call ignores this: its socket owns the end.
  def handle_info({:voice_abandon, carrier_call_id, reason}, %{socket: nil} = state)
      when is_nil(carrier_call_id) or carrier_call_id == state.carrier_call_id,
      do: state |> end_call(reason) |> noreply()

  def handle_info({:voice_abandon, _carrier_call_id, _reason}, state), do: {:noreply, state}

  def handle_info({:voice_drain, from, ref}, state) do
    state = %{state | drain_waiters: [{from, ref} | state.drain_waiters]}
    state |> notice_then_end(:draining, draining_notice()) |> noreply()
  end

  def handle_info(:voice_drain_now, state), do: state |> end_call(:draining) |> noreply()

  def handle_info(:retry_metering, %{phase: :metering_pending} = state) do
    state = cancel(state, :retry_metering)
    state |> attempt_finalize_metering() |> noreply()
  end

  def handle_info(:retry_metering, state), do: {:noreply, state}

  def handle_info({:timer, name, event}, state) do
    state = %{state | timer_refs: Map.delete(state.timer_refs, name)}
    state |> timer(event) |> noreply()
  end

  # The Group's call preferences, read by the profile task. After the profile
  # deadline the model has started with the platform voice already.
  def handle_info({:call_preferences, prefs}, %{profile_task: {_task, _started}} = state),
    do: noreply(%{state | voice: SalixVoice.Voices.session_voice(prefs)})

  def handle_info({:call_preferences, _prefs}, state), do: noreply(state)

  # The Router's identity, read before its context. Kept for the profile
  # deadline, which then speaks as the Router without the context.
  def handle_info({:router_identity, persona}, %{profile_task: {_task, _started}} = state)
      when is_map(persona),
      do: noreply(set_identity(state, persona))

  def handle_info({:router_identity, _persona}, state), do: noreply(state)

  def handle_info({ref, result}, %{profile_task: {%Task{ref: ref}, _started}} = state) do
    SystemsRuntime.Proc.demonitor(ref, [:flush])
    state |> profile_done(result) |> noreply()
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{profile_task: {%Task{ref: ref}, _}} = state
      ),
      do: state |> profile_done({:error, "error"}) |> noreply()

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{socket_ref: ref} = state) do
    state = %{state | socket_ref: nil}

    if clean_exit?(reason),
      do: %{state | socket: nil} |> end_call(:caller_hangup) |> noreply(),
      else: state |> lose_socket(:carrier_error) |> noreply()
  end

  def handle_info({:EXIT, pid, reason}, %{model_pid: pid} = state) do
    state = %{state | model_closed?: true, model_pid: nil} |> mark_model_closed()

    cond do
      state.phase == :ending ->
        state |> finalize() |> noreply()

      true ->
        Logger.warning("voice model exited call=#{state.call_id} reason=#{inspect(reason)}")
        state |> end_call(:model_error) |> noreply()
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A timeout message sent just before the attach cancelled its timer is stale.
  defp timer(%{socket: socket} = state, :attach_timeout)
       when SystemsRuntime.Proc.is_process(socket), do: state

  defp timer(state, :attach_timeout), do: end_call(state, :attach_timeout)
  defp timer(state, :max_duration), do: notice_then_end(state, :max_duration, max_notice())
  defp timer(state, :key_expired), do: notice_then_end(state, :revoked, revoked_notice())

  defp timer(state, :model_start_timeout) do
    if state.model_started_mono, do: state, else: end_call(state, :model_error)
  end

  defp timer(state, :closing_done) do
    case state.closing do
      %{reason: reason} -> end_call(state, reason)
      nil -> state
    end
  end

  defp timer(state, :model_close_wait), do: finalize(state)

  defp timer(%{phase: :metering_pending} = state, :retry_metering),
    do: attempt_finalize_metering(state)

  defp timer(%{profile_task: {task, _started}} = state, :profile_deadline) do
    case SystemsRuntime.Task.shutdown(task, :brutal_kill) do
      # The result arrived just as the deadline fired.
      {:ok, result} ->
        profile_done(state, result)

      _ ->
        Logger.warning(
          "voice call profile timed out call=#{state.call_id} group=#{state.group_id}"
        )

        case state.identity do
          %{} = persona -> profile_done(state, {:persona_partial, persona})
          nil -> profile_done(state, {:error, "timeout"})
        end
    end
  end

  defp timer(%{reconnecting?: true} = state, :reconnect_expired) do
    Logger.info("voice call reconnect window ended call=#{state.call_id}")
    end_call(state, :carrier_error)
  end

  defp timer(state, :speaking_done), do: refresh_call_state(state)

  defp timer(state, _event), do: state

  # Wait for both ends of the audio path. Either may become ready first.
  # GPT-Live opens the conversation from the greeting given twice: as a
  # developer message in the session's startup input (`start_model/1`), and
  # once started as commentary with no delegation. The carrier must keep
  # sending input audio, including silence:
  # https://developers.openai.com/api/docs/guides/live-conversations#greet-before-the-caller-speaks
  # The Router is not woken at the start: it hears each request as a
  # delegation, and the call's end.
  defp maybe_greet(%{phase: :live, closing: nil, greeted: false} = state)
       when is_integer(state.model_started_mono) and SystemsRuntime.Proc.is_process(state.socket) do
    append(state, :commentary, nil, state.greeting)
    %{state | greeted: true}
  end

  defp maybe_greet(state), do: state

  defp model_event(state, {:started, session_id}) do
    # The GPT-Live session id is what the provider needs to look into a call.
    unless state.model_started_mono,
      do: Logger.info("voice model started call=#{state.call_id} session=#{inspect(session_id)}")

    state = %{state | model_started_mono: state.model_started_mono || now()}
    state = state |> cancel(:model_start) |> maybe_greet()

    Enum.each(:queue.to_list(state.prebuffer), &state.model_mod.send_audio(state.model_pid, &1))
    %{state | prebuffer: :queue.new(), prebuffer_bytes: 0}
  end

  defp model_event(state, {:audio, audio}) do
    to_socket(state, {:voice_call, :audio, audio})
    state = speak(state, audio)

    case state.closing do
      %{} -> schedule(state, :closing_quiet, state.timers.quiet_ms, :closing_done)
      nil -> state
    end
  end

  defp model_event(state, {:input_transcript, text, final?, offset_ms}) when is_binary(text) do
    to_socket(state, {:voice_call, :transcript, :caller, text, final?})

    if final?,
      do: %{state | ledger: Transcript.add_caller(state.ledger, text, offset_ms)},
      else: state
  end

  defp model_event(state, {:output_transcript, text, final?}) when is_binary(text) do
    to_socket(state, {:voice_call, :transcript, :agent, text, final?})
    if final?, do: %{state | ledger: Transcript.add_agent(state.ledger, text)}, else: state
  end

  defp model_event(state, {:delegation, id, offset_ms}) when is_binary(id) do
    if state.phase != :live or Map.has_key?(state.delegations, id) do
      state
    else
      delegation = %{
        offset_ms: offset_ms,
        created_mono: now(),
        status: :pending,
        timers: [
          SystemsClock.send_after(
            SystemsRuntime.Proc.self(),
            {:progress, id, :thinking},
            state.timers.progress_thinking_ms
          ),
          SystemsClock.send_after(
            SystemsRuntime.Proc.self(),
            {:progress, id, :apology},
            state.timers.progress_apology_ms
          )
        ]
      }

      SystemsClock.send_after(
        SystemsRuntime.Proc.self(),
        {:flush_delegation, id},
        state.timers.delegation_settle_ms
      )

      %{state | delegations: Map.put(state.delegations, id, delegation)}
      |> delegation_update(id, "started", nil)
      |> refresh_call_state()
    end
  end

  defp model_event(state, :speech_started) do
    to_socket(state, {:voice_call, :clear})
    refresh_call_state(%{state | speaking_until: nil})
  end

  defp model_event(state, {:closed, reason, usage}) do
    state =
      %{
        state
        | model_closed?: true,
          model_usage: if(is_map(usage), do: usage, else: %{}),
          model_transport_lost?: reason == "connection_lost"
      }
      |> mark_model_closed()

    if state.phase == :ending,
      do: finalize(state),
      else: end_call(state, model_close_reason(reason))
  end

  defp model_event(state, {:error, error}) do
    if state.model_started_mono do
      Logger.warning("voice model command error call=#{state.call_id} error=#{inspect(error)}")
      state
    else
      end_call(state, :model_error)
    end
  end

  defp model_event(state, _event), do: state

  defp mark_model_closed(%{model_closed_mono: nil} = state),
    do: %{state | model_closed_mono: now()}

  defp mark_model_closed(state), do: state

  defp model_close_reason("expired"), do: :max_duration
  defp model_close_reason("remote_hangup"), do: :caller_hangup
  defp model_close_reason(reason) when reason in ["content", "connection_lost"], do: :model_error
  defp model_close_reason(_reason), do: :completed

  defp model_send_audio(state, audio) do
    state.model_mod.send_audio(state.model_pid, audio)
    state
  end

  defp prebuffer(state, audio) do
    limit = div(SalixVoice.Carrier.bytes_per_second(state.audio_format) * @prebuffer_ms, 1000)
    queue = :queue.in(audio, state.prebuffer)

    trim_prebuffer(
      %{state | prebuffer: queue, prebuffer_bytes: state.prebuffer_bytes + byte_size(audio)},
      limit
    )
  end

  defp trim_prebuffer(%{prebuffer_bytes: bytes} = state, limit) when bytes <= limit, do: state

  defp trim_prebuffer(state, limit) do
    {{:value, oldest}, rest} = :queue.out(state.prebuffer)

    trim_prebuffer(
      %{state | prebuffer: rest, prebuffer_bytes: state.prebuffer_bytes - byte_size(oldest)},
      limit
    )
  end

  # -- Delegation bridge -------------------------------------------------------

  defp flush_delegation(state, id) do
    case state.delegations do
      %{^id => %{status: :pending} = delegation} when state.phase == :live ->
        {caller_text, ledger} = Transcript.take_caller(state.ledger, delegation.offset_ms)
        state = %{state | ledger: ledger}
        recent = ledger |> Transcript.recent_turns() |> without_request(caller_text)
        enqueue_delegation(state, id, caller_text, recent)
        state

      _ ->
        state
    end
  end

  # The request's own words are given once, as what the caller said.
  defp without_request(turns, ""), do: turns

  defp without_request(turns, caller_text) do
    case List.last(turns) do
      {:caller, text} ->
        rest = text |> String.trim() |> String.replace_suffix(caller_text, "") |> String.trim()
        if rest == "", do: Enum.drop(turns, -1), else: List.replace_at(turns, -1, {:caller, rest})

      _ ->
        turns
    end
  end

  defp enqueue_delegation(state, id, caller_text, recent) do
    parent = SystemsRuntime.Proc.self()

    enqueue_router_input(
      state,
      delegation_content(state, id, caller_text, recent),
      delegation_metadata(state, id),
      source_message_id(state, id),
      [trusted_source_text: caller_text],
      &send(parent, {:delegation_enqueued, id, &1})
    )
  end

  # Sent only for a call that was greeted. The actor may stop before the task
  # finishes, so the task logs its own failure. A Router call's transcript is
  # archived first, so the input can name the file.
  defp enqueue_call_ended(%{greeted: true} = state, pending) do
    call_id = state.call_id
    archive = archive_plan(state)

    content = fn ->
      archived = if archive, do: run_archive(state, archive)
      call_ended_content(state, pending, archived)
    end

    enqueue_router_input(
      state,
      content,
      call_metadata(state)
      |> Map.merge(%{"event_type" => "voice.call_ended", "event_id" => call_id}),
      source_message_id(state, "end"),
      [],
      fn
        {:ok, _} ->
          :ok

        result ->
          Logger.warning(
            "voice call end ingress failed call=#{call_id} reason=#{inspect(result)}"
          )
      end
    )
  end

  defp enqueue_call_ended(_state, _pending), do: nil

  # Returns the task pid, or nil when the task could not start.
  defp enqueue_router_input(state, content, metadata, source_message_id, opts, on_result) do
    ingress = SystemsRuntime.get_env(:salix_voice, :ingress_mod, SalixIM.ProviderConnects)

    SystemsRuntime.TaskSupervisor.start_child(SalixVoice.TaskSupervisor, fn ->
      content = if is_function(content, 0), do: content.(), else: content

      result =
        try do
          ingress.enqueue_group_router_im_provider_message(
            state.group_id,
            content,
            metadata,
            source_message_id,
            Keyword.put(opts, :session_name, "Voice call")
          )
        catch
          kind, reason -> {:error, {kind, reason}}
        end

      on_result.(result)
    end)
    |> case do
      {:ok, pid} -> pid
      _other -> nil
    end
  catch
    # The task supervisor is gone: the node is shutting down.
    :exit, _reason -> nil
  end

  # A Router call with something said (two turns or more than the call-end
  # input carries) keeps its transcript in the Router's VFS. Returns
  # `{agent_id, path, markdown}` or nil.
  defp archive_plan(%{router_call?: true, identity: %{agent_id: agent_id}} = state)
       when is_binary(agent_id) do
    turns = Transcript.turns(state.ledger, @max_archive_bytes)
    bytes = turns |> Enum.map(fn {_role, text} -> byte_size(text) end) |> Enum.sum()

    if length(turns) >= 2 or bytes > @max_transcript_bytes do
      date = SystemsClock.utc_now() |> DateTime.to_date() |> Date.to_iso8601()
      path = "/memory/calls/#{date}-#{state.call_id}.md"
      {agent_id, path, transcript_markdown(state, turns)}
    end
  end

  defp archive_plan(_state), do: nil

  defp transcript_markdown(state, turns) do
    name = state.identity.name
    seconds = ceil_seconds(state.ended_mono - state.started_mono)

    header = [
      "# Voice call #{state.call_id}",
      "",
      "- Ended: #{DateTime.to_iso8601(DateTime.truncate(SystemsClock.utc_now(), :second))}",
      "- Duration: #{seconds} s",
      "- Carrier: #{carrier_label(state.carrier)}",
      "- End: #{end_reason_label(state.end_reason)}",
      ""
    ]

    body =
      Enum.map(turns, fn
        {:caller, text} -> "**Caller:** " <> text <> "\n"
        {:agent, text} -> "**#{name}:** " <> text <> "\n"
      end)

    Enum.join(header ++ body, "\n")
  end

  # Runs in the call-end task. Returns the path when the write succeeded.
  defp run_archive(state, {agent_id, path, markdown}) do
    persona = SystemsRuntime.get_env(:salix_voice, :persona_mod, SalixVoice.RouterPersona)

    write = fn ->
      persona.archive_call(agent_id, state.group_id, state.tenant_id, path, markdown)
    end

    case SystemsClock.run_bounded(write, @archive_wait_ms) do
      {:ok, :ok} ->
        path

      other ->
        Logger.warning(
          "voice call transcript archive failed call=#{state.call_id} result=#{inspect(other)}"
        )

        nil
    end
  end

  @doc false
  def source_message_id(state, delegation_id),
    do: "im_provider:voice:#{state.connect_id}:#{state.call_id}:#{delegation_id}"

  defp delegation_metadata(state, id) do
    state
    |> call_metadata()
    |> Map.merge(%{"message_id" => id, "event_type" => "voice.delegation", "event_id" => id})
  end

  defp call_metadata(state) do
    %{
      "provider" => "voice",
      "connect_id" => state.connect_id,
      "chat_id" => state.call_id,
      "chat_type" => "private",
      "from_user_id" => state.caller["value"],
      "from_username" => state.display_name || state.caller["value"],
      "source_sent_at_ms" => SystemsClock.system_time(:millisecond),
      "source_actor_type" => "provider_user"
    }
    |> Map.merge(caller_authority(state))
  end

  # A WebSocket caller acts with its voice key creator's authority, like the
  # `api` provider; a phone caller is a provider user.
  defp caller_authority(%{caller: %{"kind" => "api_key"}, key_id: key_id} = state)
       when is_binary(key_id) do
    %{
      "from_user_id" => "api_key:" <> key_id,
      "api_key_id" => key_id,
      "api_key_name" => state.key_name,
      "api_key_principal" => state.principal,
      "source_actor_type" => "provider_system"
    }
  end

  defp caller_authority(_state), do: %{}

  defp delegation_content(state, id, caller_text, recent) do
    caller_line =
      case caller_text do
        "" -> "The caller's words were not transcribed yet."
        text -> "The caller said: \"#{text}\""
      end

    voice = if state.router_call?, do: "You (voice)", else: "Voice assistant"

    recent_lines =
      case recent do
        [] ->
          []

        turns ->
          [
            "The newest part of the call, oldest first, for what the caller refers to:"
            | Enum.map(turns, fn
                {:caller, text} -> "Caller: " <> text
                {:agent, text} -> voice <> ": " <> text
              end)
          ]
      end

    Enum.join(
      [
        "Live voice call (#{carrier_label(state.carrier)}). The caller is on the line now, " <>
          "and the voice assistant handed this request to you."
      ] ++
        [caller_line] ++
        recent_lines ++
        [
          "Answer with im_api.voice.say (call_id #{state.call_id}, delegation_id #{id}) in " <>
            "short spoken sentences. Use im_api.voice.note for quiet progress and " <>
            "im_api.voice.hang_up to end the call. If the caller asks you to remember " <>
            "something or changes a preference, save it to your memory before you answer. " <>
            "For work that takes more than a few seconds, start a Task and confirm it at once " <>
            "with im_api.voice.say and its task_id and task_title."
        ],
      "\n"
    )
  end

  defp call_ended_content(state, pending, archived) do
    seconds = ceil_seconds(state.ended_mono - state.started_mono)

    pending_line =
      case pending do
        0 -> []
        1 -> ["One caller request was still unanswered."]
        n -> ["#{n} caller requests were still unanswered."]
      end

    # Answers held for a socket that did not come back.
    unheard =
      state.held_speech
      |> Enum.map(fn {_kind, id, _text} -> id end)
      |> Enum.uniq()
      |> Enum.count(&match?(%{status: status} when status != :pending, state.delegations[&1]))

    pending_line =
      case unheard do
        0 -> pending_line
        1 -> pending_line ++ ["The caller did not hear the answer to one request."]
        n -> pending_line ++ ["The caller did not hear the answers to #{n} requests."]
      end

    archive_line =
      case archived do
        nil -> []
        path -> ["The full transcript of the call is saved at #{path}."]
      end

    memory_line =
      if state.router_call?,
        do: [
          "If the caller shared lasting facts or preferences on the call, save them to your " <>
            "memory under /memory/."
        ],
        else: []

    Enum.join(
      [
        "The live voice call (#{carrier_label(state.carrier)}, call_id #{state.call_id}) has " <>
          "ended after #{seconds} s: #{end_reason_label(state.end_reason)} " <>
          "(reason #{state.end_reason})."
      ] ++
        pending_line ++
        transcript_lines(state) ++
        archive_line ++
        memory_line ++
        [
          "The caller can no longer hear you. Do not use im_api.voice operations for this call. " <>
            "If you promised something on the call, or something still needs action or an " <>
            "answer, continue it in the Comma conversation. Otherwise send nothing."
        ],
      "\n"
    )
  end

  # A Router call is the Router's own conversation with the caller, so the
  # Router gets what was said, as it remembers a chat.
  defp transcript_lines(%{router_call?: true, ledger: ledger}) do
    case Transcript.turns(ledger, @max_transcript_bytes) do
      [] ->
        []

      turns ->
        [
          "You spoke as yourself on this call. What was said (newest part), for your " <>
            "memory like any conversation with the caller:"
          | Enum.map(turns, fn
              {:caller, text} -> "Caller: " <> text
              {:agent, text} -> "You: " <> text
            end)
        ]
    end
  end

  defp transcript_lines(_state), do: []

  defp end_reason_label(:caller_hangup), do: "the caller hung up"
  defp end_reason_label(:agent_hangup), do: "you ended the call"
  defp end_reason_label(:max_duration), do: "the call reached its time limit"
  defp end_reason_label(:revoked), do: "the caller's access was revoked"
  defp end_reason_label(:draining), do: "the voice service restarted"
  defp end_reason_label(:busy), do: "another call of this Group was active"
  defp end_reason_label(:model_error), do: "the voice model failed"
  defp end_reason_label(:carrier_error), do: "the call connection failed"
  defp end_reason_label(:completed), do: "the voice session completed"
  defp end_reason_label(_reason), do: "the call stopped"

  defp carrier_label(:twilio), do: "phone"
  defp carrier_label(:websocket), do: "voice app"
  defp carrier_label(other), do: to_string(other)

  defp delegation_enqueued(state, _id, {:ok, _}), do: state

  defp delegation_enqueued(state, id, result) do
    Logger.warning(
      "voice delegation ingress failed call=#{state.call_id} reason=#{inspect(result)}"
    )

    case state.delegations do
      %{^id => %{status: :pending}} when state.phase == :live ->
        state
        |> say_for_caller(
          :instructions,
          id,
          "The assistant cannot take this request right now. Tell the caller briefly and offer to try again later."
        )
        |> finish_delegation(id, :done, "failed")
        |> delegation_update(id, "failed", nil)

      _ ->
        state
    end
  end

  defp progress(state, id, stage) do
    case state.delegations do
      %{^id => %{status: :pending}} when state.phase == :live ->
        state =
          case stage do
            :thinking ->
              append(state, :thinking, id, @thinking_progress)
              state

            # An apology for a wait would be stale after a resume.
            :apology when state.reconnecting? ->
              state

            :apology ->
              say_for_caller(state, :commentary, id, @apology)
          end

        delegation_update(state, id, "progress", nil)

      _ ->
        state
    end
  end

  defp answer_delegation(state, nil, _text), do: state

  defp answer_delegation(state, id, text) do
    case state.delegations do
      %{^id => %{status: status}} when status in [:pending, :task] ->
        state
        |> finish_delegation(id, :done, "answered")
        |> delegation_update(id, "done", text)

      _ ->
        state
    end
  end

  # A request handed to a Worker Task: no progress prompts, not unanswered
  # at the call's end, and the client keeps showing its Task as working.
  defp hand_off(state, id, task, text) do
    state
    |> put_task(id, task)
    |> finish_delegation(id, :task, "task")
    |> delegation_update(id, "progress", text)
  end

  # The Task's result answers every request of the call handed to it.
  defp finish_task(state, task_id, text) do
    state.delegations
    |> Enum.filter(fn {_id, delegation} ->
      delegation.status == :task and delegation[:task_id] == task_id
    end)
    |> Enum.sort_by(fn {_id, delegation} -> delegation.created_mono end)
    |> Enum.reduce(state, fn {id, _delegation}, state -> answer_delegation(state, id, text) end)
  end

  defp finish_delegation(state, id, status, outcome) do
    delegation = Map.fetch!(state.delegations, id)
    Enum.each(delegation.timers, &SystemsClock.cancel_timer/1)

    # A request is measured once: until it is answered or handed to a Task.
    if delegation.status == :pending,
      do: SalixVoice.Telemetry.delegation_stop(now() - delegation.created_mono, outcome)

    %{
      state
      | delegations: Map.put(state.delegations, id, %{delegation | status: status, timers: []})
    }
    |> refresh_call_state()
  end

  # A `voice.say` or `voice.note` that names a Task keeps it on the
  # delegation; the client shows it with the delegation's progress.
  defp put_task(state, nil, _task), do: state

  defp put_task(state, id, task) do
    case state.delegations do
      %{^id => delegation} when task != %{} ->
        %{state | delegations: Map.put(state.delegations, id, Map.merge(delegation, task))}

      _ ->
        state
    end
  end

  defp task_fields(request) do
    %{task_id: task_field(request["task_id"]), task_title: task_field(request["task_title"])}
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp task_field(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value when byte_size(value) <= @max_task_field_bytes -> value
      _ -> nil
    end
  end

  defp task_field(_value), do: nil

  # Quiet progress from the Router: the delegation is being worked on.
  defp delegation_progress(state, nil, _text), do: state

  defp delegation_progress(state, id, text) do
    case state.delegations do
      %{^id => %{status: :pending} = delegation} ->
        %{
          state
          | delegations: Map.put(state.delegations, id, Map.put(delegation, :working, true))
        }
        |> delegation_update(id, "progress", text)
        |> refresh_call_state()

      %{^id => %{status: :task}} ->
        delegation_update(state, id, "progress", text)

      _ ->
        state
    end
  end

  # `delegation.updated` for the client: status, an optional short summary
  # and the Task the Router named. The delegation keeps its latest update,
  # which a resumed socket gets again.
  defp delegation_update(state, id, status, text) do
    case state.delegations do
      %{^id => delegation} ->
        update = %{
          delegation_id: id,
          status: status,
          summary: summary(text),
          task_id: delegation[:task_id],
          task_title: delegation[:task_title]
        }

        to_socket(state, {:voice_call, :delegation, update})
        delegation = Map.merge(delegation, %{last_update: update, updated_mono: now()})
        delegations = Map.put(state.delegations, id, delegation)
        %{state | delegations: delegations}

      _ ->
        state
    end
  end

  # After a resume the client gets the latest update of each open request and
  # of the newest `@replayed_finished` finished ones, whenever the old socket
  # stopped receiving. The client merges updates by delegation ID.
  defp replay_delegations(state) do
    {open, finished} =
      state.delegations
      |> Enum.filter(fn {_id, delegation} -> Map.has_key?(delegation, :last_update) end)
      |> Enum.split_with(fn {_id, delegation} -> delegation.status in [:pending, :task] end)

    finished =
      finished
      |> Enum.sort_by(fn {_id, delegation} -> delegation.updated_mono end, :desc)
      |> Enum.take(@replayed_finished)

    (open ++ finished)
    |> Enum.sort_by(fn {_id, delegation} -> delegation.created_mono end)
    |> Enum.each(fn {_id, delegation} ->
      to_socket(state, {:voice_call, :delegation, delegation.last_update})
    end)

    state
  end

  defp summary(text) when is_binary(text) do
    text = String.trim(text)

    if byte_size(text) <= @max_summary_bytes do
      text
    else
      text
      |> String.graphemes()
      |> Enum.reduce_while({"", 0}, fn grapheme, {acc, size} ->
        size = size + byte_size(grapheme)

        if size > @max_summary_bytes - 3,
          do: {:halt, {acc, size}},
          else: {:cont, {acc <> grapheme, size}}
      end)
      |> elem(0)
      |> Kernel.<>("…")
    end
  end

  defp summary(_text), do: nil

  # -- Call state --------------------------------------------------------------

  # Agent audio plays until about the end of what the model sent; the call is
  # `speaking` until then.
  defp speak(state, audio) do
    now_ms = SystemsClock.monotonic_time(:millisecond)

    ms =
      try do
        SalixVoice.Carrier.audio_ms(byte_size(audio), state.audio_format)
      rescue
        _ -> 0
      end

    until = max(state.speaking_until || now_ms, now_ms) + ms
    speaking? = state.call_state == :speaking
    state = %{state | speaking_until: until}
    if speaking?, do: state, else: refresh_call_state(state)
  end

  # The state the client shows, sent when it changes: `speaking` while agent
  # audio plays, `working` while the Router reports progress on a request,
  # `thinking` while a request waits for the Router, else `listening`.
  defp refresh_call_state(%{phase: :live} = state) do
    now_ms = SystemsClock.monotonic_time(:millisecond)
    pending = for {_id, %{status: :pending} = d} <- state.delegations, do: d

    call_state =
      cond do
        is_integer(state.speaking_until) and state.speaking_until > now_ms -> :speaking
        Enum.any?(pending, &Map.get(&1, :working, false)) -> :working
        pending != [] -> :thinking
        true -> :listening
      end

    state =
      if call_state == :speaking,
        do: schedule(state, :speaking, state.speaking_until - now_ms, :speaking_done),
        else: cancel(state, :speaking)

    if call_state != state.call_state and SystemsRuntime.Proc.is_process(state.socket) do
      to_socket(state, {:voice_call, :state, call_state})
      %{state | call_state: call_state}
    else
      state
    end
  end

  defp refresh_call_state(state), do: state

  # -- Reconnect ---------------------------------------------------------------

  # A lost WebSocket keeps the call (and its model session) for
  # `reconnect_grace_ms`; audio for the caller is dropped meanwhile. Any other
  # carrier, or a call already closing, ends with `reason`.
  defp lose_socket(%{phase: :live} = state, reason) do
    if state.socket_ref, do: SystemsRuntime.Proc.demonitor(state.socket_ref, [:flush])
    state = %{state | socket: nil, socket_ref: nil, call_state: nil}
    grace = state.timers.reconnect_grace_ms

    if state.carrier == :websocket and state.closing == nil and is_integer(grace) and grace > 0 do
      Logger.info("voice call reconnecting call=#{state.call_id} grace_ms=#{grace}")

      %{state | reconnecting?: true}
      |> hold_group(true)
      |> schedule(:reconnect, grace, :reconnect_expired)
    else
      end_call(state, reason)
    end
  end

  defp lose_socket(state, _reason), do: state

  # While waiting for a resume the call does not hold the Group: a new call
  # may start (and ends this one). Revocation still reaches it.
  defp hold_group(state, true) do
    _ = :pg.leave(@pg, {:group_call, state.group_id}, SystemsRuntime.Proc.self())
    :ok = :pg.join(@pg, {:group_call_held, state.group_id}, SystemsRuntime.Proc.self())
    state
  end

  defp hold_group(state, false) do
    _ = :pg.leave(@pg, {:group_call_held, state.group_id}, SystemsRuntime.Proc.self())
    :ok = :pg.join(@pg, {:group_call, state.group_id}, SystemsRuntime.Proc.self())
    state
  end

  defp group_taken?(state) do
    :pg.get_members(@pg, {:group_call, state.group_id})
    |> Enum.any?(&(&1 != SystemsRuntime.Proc.self()))
  end

  # `<call_id>.<secret>`: the call id finds the call, the secret proves the
  # socket's client received `session.started` for it.
  defp resume_token(call_id) do
    call_id <> "." <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(24), padding: false)
  end

  defp resume_token?(state, token) when is_binary(token),
    do:
      :crypto.hash_equals(:crypto.hash(:sha256, token), :crypto.hash(:sha256, state.resume_token))

  defp resume_token?(_state, _token), do: false

  # -- Ending ------------------------------------------------------------------

  # Ask the model to tell the caller why the call ends, then end after the
  # notice audio goes quiet or `notice_max_ms`. Without audio flowing the call
  # ends at once.
  defp notice_then_end(%{phase: :live} = state, reason, notice) do
    cond do
      state.closing != nil ->
        state

      state.model_started_mono && state.socket ->
        append(state, :instructions, nil, notice)
        start_closing(state, reason, state.timers.notice_max_ms)

      true ->
        end_call(state, reason)
    end
  end

  defp notice_then_end(state, _reason, _notice), do: state

  defp start_closing(state, reason, max_ms) do
    %{state | closing: %{reason: reason}}
    |> schedule(:closing_max, max_ms, :closing_done)
  end

  defp end_call(%{phase: :live} = state, reason) do
    state = state |> cancel_all() |> stop_profile()
    pending = Enum.count(state.delegations, fn {_id, d} -> d.status == :pending end)

    Enum.each(state.delegations, fn {_id, delegation} ->
      Enum.each(delegation.timers, &SystemsClock.cancel_timer/1)
    end)

    to_socket(state, {:voice_call, :end, reason})
    if state.group_monitor, do: :pg.demonitor(@pg, state.group_monitor)
    _ = :pg.leave(@pg, {:group_call, state.group_id}, SystemsRuntime.Proc.self())
    _ = :pg.leave(@pg, {:group_call_held, state.group_id}, SystemsRuntime.Proc.self())
    if state.key_id, do: :pg.leave(@pg, {:voice_key, state.key_id}, SystemsRuntime.Proc.self())

    state = %{state | phase: :ending, end_reason: reason, ended_mono: now(), closing: nil}
    enqueue_call_ended(state, pending)

    if state.model_pid && not state.model_closed? do
      close_model(state)
      schedule(state, :model_close_wait, state.timers.model_close_wait_ms, :model_close_wait)
    else
      finalize(state)
    end
  end

  defp end_call(state, _reason), do: state

  defp close_model(state) do
    state.model_mod.close(state.model_pid)
  catch
    _, _ -> :ok
  end

  defp finalize(%{phase: :ending} = state) do
    state = cancel_all(state)

    # A model that did not confirm its close within the wait is stopped, so
    # no session outlives its call.
    if SystemsRuntime.Proc.is_process(state.model_pid) and not state.model_closed?,
      do: SystemsRuntime.Proc.exit(state.model_pid, :kill)

    for {id, %{status: :pending}} <- state.delegations do
      SalixVoice.Telemetry.delegation_stop(
        now() - state.delegations[id].created_mono,
        "abandoned"
      )
    end

    SalixVoice.Telemetry.call_stop(
      state.ended_mono - state.started_mono,
      state.carrier,
      state.end_reason
    )

    attrs = state.pending_metering_attrs || metering_attrs(state)
    attempt_finalize_metering(%{state | pending_metering_attrs: attrs})
  end

  defp finalize(state), do: state

  defp attempt_finalize_metering(%{pending_metering_attrs: attrs} = state) when is_map(attrs) do
    case SalixVoice.charge(state.group_id, attrs, "call=#{state.call_id}") do
      :ok ->
        # Leave synchronously so the call is gone from `:pg` before the actor stops.
        _ = :pg.leave(@pg, {:call, state.call_id}, SystemsRuntime.Proc.self())
        _ = :pg.leave(@pg, :calls, SystemsRuntime.Proc.self())

        for {from, ref} <- state.drain_waiters,
            do: SystemsRuntime.Proc.send(from, {:voice_drained, ref, state.call_id})

        %{state | phase: :finalized, pending_metering_attrs: nil, drain_waiters: []}

      {:error, reason} ->
        Logger.warning(
          "voice call metering deferred call=#{state.call_id} reason=#{inspect(reason)}; scheduling retry"
        )

        %{state | phase: :metering_pending}
        |> schedule(:retry_metering, metering_retry_ms(), :retry_metering)
    end
  end

  defp metering_retry_ms do
    SystemsRuntime.get_env(:salix_voice, :metering_retry_ms, 500)
  end

  @doc false
  def metering_attrs(state) do
    elapsed_model_seconds =
      if is_integer(state.model_started_mono),
        do:
          ceil_seconds((state.model_closed_mono || state.ended_mono) - state.model_started_mono),
        else: 0

    # A reported total is authoritative. After a transport loss the usage is
    # only the last snapshot, so the session's elapsed time is the floor.
    model_seconds =
      case state.model_usage do
        %{"seconds" => seconds} when is_number(seconds) and seconds >= 0 ->
          if state.model_transport_lost?,
            do: max(ceil(seconds), elapsed_model_seconds),
            else: ceil(seconds)

        _ ->
          elapsed_model_seconds
      end

    # Twilio bills the call from the answered webhook; a WebSocket session
    # counts only while its socket was attached.
    carrier_start = if state.carrier == :twilio, do: state.started_mono, else: state.attached_mono

    carrier_seconds =
      if is_integer(carrier_start), do: ceil_seconds(state.ended_mono - carrier_start), else: 0

    admission = Map.get(state, :billing_admission) || %{}

    %{
      source_key: "voice:#{state.carrier}:#{state.carrier_call_id}",
      call_id: state.call_id,
      group_id: state.group_id,
      tenant_id: state.tenant_id,
      connect_id: state.connect_id,
      carrier: to_string(state.carrier),
      key_id: state.key_id,
      provider: "openai",
      sku: state.sku,
      components: [
        %{component: :model_seconds, meter_unit: :second, quantity: model_seconds},
        %{component: :carrier_seconds, meter_unit: :second, quantity: carrier_seconds}
      ],
      metered_at: SystemsClock.utc_now(),
      authorized_at: admission[:authorized_at],
      binding_version: admission[:binding_version],
      owner_snapshot: admission[:owner_snapshot]
    }
  end

  defp ceil_seconds(native) do
    ms = System.convert_time_unit(max(native, 0), :native, :millisecond)
    div(ms + 999, 1000)
  end

  # Crash reports and `:sys.get_status/1` never show the model key, even
  # before the model has started.
  @impl GenServer
  def format_status(status) do
    Map.update(status, :state, nil, fn
      %{} = state ->
        state
        |> redact(:resume_token)
        |> then(fn
          %{model_settings: %{} = settings} = state ->
            %{state | model_settings: Map.replace(settings, "openai_api_key", :redacted)}

          state ->
            state
        end)

      state ->
        state
    end)
  end

  defp redact(state, key) do
    if Map.has_key?(state, key), do: Map.put(state, key, :redacted), else: state
  end

  @impl GenServer
  def terminate(_reason, state) do
    state =
      case state.phase do
        :live -> state |> end_call(:other)
        _ -> state
      end

    state = finalize(state)

    if state.phase == :metering_pending and is_map(state.pending_metering_attrs) do
      case SalixVoice.MeteringSpool.persist(
             state.group_id,
             state.pending_metering_attrs,
             "call=#{state.call_id}"
           ) do
        :ok ->
          :ok

        {:error, spool_reason} ->
          :telemetry.execute(
            [:salix_voice, :metering, :spool_failed],
            %{count: 1},
            %{carrier: to_string(state.carrier || "unknown")}
          )

          Logger.error(
            "voice call terminate spool persist failed call=#{state.call_id} reason=#{inspect(spool_reason)}"
          )
      end
    end

    :ok
  end

  # -- Helpers -----------------------------------------------------------------

  defp noreply(%{phase: :finalized} = state), do: {:stop, :normal, state}
  defp noreply(state), do: {:noreply, state}

  defp reply(%{phase: :finalized} = state, reply), do: {:stop, :normal, reply, state}
  defp reply(state, reply), do: {:reply, reply, state}

  defp append(%{model_pid: pid} = state, kind, delegation_id, text)
       when SystemsRuntime.Proc.is_process(pid) do
    state.model_mod.append(pid, kind, delegation_id, text)
  catch
    _, _ -> :ok
  end

  defp append(_state, _kind, _delegation_id, _text), do: :ok

  # Speech for the caller. While a lost WebSocket may come back, the model
  # would speak to nobody: the newest `@max_held_speech` are held and spoken
  # once the socket resumes.
  defp say_for_caller(%{reconnecting?: true} = state, kind, delegation_id, text) do
    held = Enum.take([{kind, delegation_id, text} | state.held_speech], @max_held_speech)
    %{state | held_speech: held}
  end

  defp say_for_caller(state, kind, delegation_id, text) do
    append(state, kind, delegation_id, text)
    state
  end

  defp release_held_speech(state) do
    state.held_speech
    |> Enum.reverse()
    |> Enum.each(fn {kind, delegation_id, text} -> append(state, kind, delegation_id, text) end)

    %{state | held_speech: []}
  end

  defp to_socket(%{socket: socket}, message) when SystemsRuntime.Proc.is_process(socket),
    do: SystemsRuntime.Proc.send(socket, message)

  defp to_socket(_state, _message), do: :ok

  defp busy_key(state), do: {state.started_at_ms, state.call_id}

  defp probe_busy(state, pids) do
    for pid <- pids,
        pid != SystemsRuntime.Proc.self(),
        do:
          SystemsRuntime.Proc.send(
            pid,
            {:voice_busy_probe, SystemsRuntime.Proc.self(), busy_key(state)}
          )

    :ok
  end

  defp call_info(state) do
    agent_name = agent_name(state)

    %{
      call_id: state.call_id,
      carrier: state.carrier,
      tenant_id: state.tenant_id,
      group_id: state.group_id,
      connect_id: state.connect_id,
      caller: state.caller,
      carrier_call_id: state.carrier_call_id,
      audio_format: state.audio_format,
      key_id: state.key_id,
      display_name: state.display_name,
      started_at_ms: state.started_at_ms,
      max_duration_s: div(state.max_call_ms, 1000),
      agent_name: agent_name,
      router_call: if(agent_name, do: state.identity != nil),
      resume_token: if(state.carrier == :websocket, do: state.resume_token)
    }
  end

  # Undecided while the profile still runs: the client keeps the name it
  # shows until `call.identity`.
  defp agent_name(%{identity: %{name: name}}), do: name
  defp agent_name(%{profile_task: nil}), do: "Comma"
  defp agent_name(_state), do: nil

  defp schedule(state, _name, nil, _event), do: state

  defp schedule(state, name, ms, event) do
    state = cancel(state, name)
    ref = SystemsClock.send_after(SystemsRuntime.Proc.self(), {:timer, name, event}, max(ms, 0))
    %{state | timer_refs: Map.put(state.timer_refs, name, ref)}
  end

  defp schedule_expiry(state, nil), do: state

  defp schedule_expiry(state, %DateTime{} = expires_at),
    do: schedule_expiry(state, DateTime.to_unix(expires_at, :millisecond))

  defp schedule_expiry(state, expires_at_ms) when is_integer(expires_at_ms),
    do:
      schedule(
        state,
        :key_expiry,
        expires_at_ms - SystemsClock.system_time(:millisecond),
        :key_expired
      )

  defp schedule_expiry(state, _other), do: state

  defp cancel(state, name) do
    case Map.pop(state.timer_refs, name) do
      {nil, _refs} ->
        state

      {ref, refs} ->
        SystemsClock.cancel_timer(ref)
        %{state | timer_refs: refs}
    end
  end

  defp cancel_all(state) do
    Enum.each(state.timer_refs, fn {_name, ref} -> SystemsClock.cancel_timer(ref) end)
    %{state | timer_refs: %{}}
  end

  defp clean_exit?(reason),
    do: reason in [:normal, :shutdown] or match?({:shutdown, _}, reason)

  defp now, do: SystemsClock.monotonic_time()

  defp revoked_notice,
    do:
      "The caller's access was revoked. Tell the caller in one short sentence that the call must end now."

  defp draining_notice,
    do:
      "The service is restarting. Tell the caller in one short sentence that the call must end now and they can call back."

  defp max_notice,
    do:
      "The call reached its time limit. Tell the caller in one short sentence that the call must end now."
end
