defmodule SalixVoice.CallActorTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixVoice"]

  alias SalixStore.{Keys, S3}
  alias SalixVoice.Model.Fake
  alias SalixVoice.{Settings, TestStubs}

  @pg SalixVoice.PG

  setup do
    S3.delete(Keys.ctl_system_voice())

    {:ok, _} =
      Settings.update(%{
        "enabled" => true,
        "openai_api_key" => "sk-test",
        "max_calls_per_node" => 50
      })

    env = [
      model_mod: Fake,
      fake_model_observer: SystemsRuntime.Proc.self(),
      test_pid: SystemsRuntime.Proc.self(),
      test_admission: :ok,
      ingress_mod: TestStubs.Ingress,
      group_directory_mod: TestStubs.GroupDirectory,
      metering_mod: TestStubs.Metering,
      profile_decider_mod: TestStubs.ProfileDecider,
      test_profile_decision: {:error, "not_configured"},
      preferences_mod: TestStubs.Preferences,
      persona_mod: TestStubs.Persona,
      fake_model_seconds: 42,
      timers: [
        delegation_settle_ms: 20,
        progress_thinking_ms: 5_000,
        progress_apology_ms: 10_000,
        model_close_wait_ms: 300,
        notice_max_ms: 300,
        hangup_max_ms: 400,
        quiet_ms: 100
      ]
    ]

    previous =
      Enum.map(env, fn {key, _} -> {key, SystemsRuntime.fetch_env(:salix_voice, key)} end)

    Enum.each(env, fn {key, value} -> SystemsRuntime.put_env(:salix_voice, key, value) end)

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> SystemsRuntime.put_env(:salix_voice, key, value)
          :error -> SystemsRuntime.delete_env(:salix_voice, key)
        end
      end

      for pid <- :pg.get_members(@pg, :calls), do: SystemsRuntime.Proc.exit(pid, :kill)
      # A killed call's ingress task would otherwise report to the next test's
      # :test_pid.
      for pid <- SystemsRuntime.TaskSupervisor.children(SalixVoice.TaskSupervisor),
          do: SystemsRuntime.Proc.exit(pid, :kill)

      S3.delete(Keys.ctl_system_voice())
      SalixCluster.NodeLifecycle.clear_draining()
    end)

    :ok
  end

  defp admit(overrides \\ %{}) do
    Map.merge(
      %{
        carrier: :websocket,
        tenant_id: "ten_1",
        group_id: "grp_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive])),
        connect_id: "conn_voice",
        caller: %{"kind" => "api_key", "value" => "key_1"},
        carrier_call_id: nil,
        audio_format: :pcmu_8k,
        key_id: "key_1",
        key_name: "Desk phone",
        principal: "api_key|key_1|comma_user|usr_creator",
        display_name: "Ada"
      },
      overrides
    )
    |> SalixVoice.admit()
  end

  test "insufficient credits refuses admission before a call or model is started" do
    SystemsRuntime.put_env(
      :salix_voice,
      :test_admission,
      {:error,
       {:billing_unavailable,
        struct!(BillingCore.FeeControl.Decision, allowed?: false, reason: "insufficient_credits")}}
    )

    group = "grp_credit_denied"

    assert {:error,
            %{
              "error_class" => "billing_unavailable",
              "reason" => "insufficient_credits",
              "retryable" => false
            }} = admit(%{group_id: group})

    refute SalixVoice.group_busy?(group)
    settle_refute_receive({:fake_model, _, {:started, _}}, 20)
    SystemsRuntime.put_env(:salix_voice, :test_admission, :ok)
    assert {:ok, %{call_id: call}} = admit(%{group_id: group})
    assert SystemsRuntime.Proc.is_process(SalixVoice.whereis(call))
  end

  test "logs the model session id once per call" do
    {:ok, %{call_id: call_id}} = admit(%{})
    {:ok, call, _info} = SalixVoice.attach(call_id, SystemsRuntime.Proc.self())
    settle_receive({:fake_model, model, {:started, _}})

    log =
      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        emit(model, call, {:started, "sess_log"})
        emit(model, call, {:started, "sess_log"})
      end)

    assert [_] = Regex.scan(~r/voice model started call=#{call_id} session="sess_log"/, log)
  end

  # Admit and attach the test process as the carrier socket; returns the call
  # pid, its info and the fake model pid.
  defp live_call(overrides \\ %{}, opts \\ []) do
    {:ok, %{call_id: call_id, token: token}} = admit(overrides)

    {:ok, call, info} =
      if token,
        do:
          SalixVoice.attach(token, SystemsRuntime.Proc.self(),
            carrier_call_id: overrides[:carrier_call_id]
          ),
        else: SalixVoice.attach(call_id, SystemsRuntime.Proc.self())

    watch(call)
    settle_receive({:fake_model, model, {:started, model_opts}})
    assert model_opts.audio_format == info.audio_format

    if Keyword.get(opts, :start_model, true) do
      emit(model, call, {:started, "sess_1"})
      settle_receive({:fake_model, ^model, {:append, :commentary, nil, _greeting}})
    end

    {call, info, model}
  end

  # Deliver a model event and wait until the call has handled it.
  defp emit(model, call, event) do
    Fake.emit(model, event)
    _ = :sys.get_state(model, :infinity)
    _ = :sys.get_state(call, :infinity)
    :ok
  end

  defp request(info, extra) do
    Map.merge(
      %{
        "group_id" => info.group_id,
        "connect_id" => info.connect_id,
        "agent_id" => "agt_router",
        "delegation_id" => nil,
        "text" => nil
      },
      extra
    )
  end

  defp provider(call, op, info, extra),
    do: GenServer.call(call, {:voice_provider, op, request(info, extra)}, :infinity)

  # Monitor a call before anything can end it: a monitor taken once the end is
  # under way finds a call that already stopped and reports `:noproc`, never
  # the `:normal` exit `await_end/2` waits for. A monitor is a signal, and a
  # message another process sends the call later may reach it first; the call
  # answers the test only once it holds the test's earlier monitor.
  defp watch(call) do
    Process.put({:watch, call}, SystemsRuntime.Proc.monitor(call))
    _ = :sys.get_state(call, :infinity)
    call
  end

  defp await_end(call, reason) do
    settle_receive({:voice_call, :end, ^reason})
    await_down(call)
  end

  defp await_down(call) do
    ref = Process.get({:watch, call}) || flunk("watch/1 the call before it can end")
    settle_receive({:DOWN, ^ref, :process, ^call, :normal})
  end

  for first <- [:model, :carrier] do
    @tag :voice_greeting
    test "greets a silent caller once when #{first} is ready first" do
      {:ok, %{call_id: id}} = admit(%{carrier: :signal, key_id: nil})
      [call] = :pg.get_members(@pg, {:call, id})
      settle_receive({:fake_model, model, {:started, _}})

      case unquote(first) do
        :model ->
          emit(model, call, {:started, "greeting-session"})
          settle_refute_receive({:fake_model, ^model, {:append, _, _, _}}, 50)
          assert {:ok, ^call, _} = SalixVoice.attach(id, SystemsRuntime.Proc.self())

        :carrier ->
          assert {:ok, ^call, _} = SalixVoice.attach(id, SystemsRuntime.Proc.self())
          settle_refute_receive({:fake_model, ^model, {:append, _, _, _}}, 50)
          emit(model, call, {:started, "greeting-session"})
      end

      settle_receive({:fake_model, ^model, {:append, :commentary, nil, greeting}})
      assert is_binary(greeting) and byte_size(greeting) > 0
      refute_received {:fake_model, ^model, {:audio, _}}
      emit(model, call, {:audio, <<1, 2, 3>>})
      settle_receive({:voice_call, :audio, <<1, 2, 3>>})

      emit(model, call, {:started, "greeting-session"})
      assert {:error, :already_attached} = SalixVoice.attach(id, SystemsRuntime.Proc.self())
      settle_refute_receive({:fake_model, ^model, {:append, _, _, _}}, 50)
    end
  end

  defp answer(choice, probability_bp),
    do: %{"choice" => choice, "probabilities_bp" => %{choice => probability_bp}}

  defp put_timer(name, ms) do
    timers = SystemsRuntime.fetch_env!(:salix_voice, :timers)
    SystemsRuntime.put_env(:salix_voice, :timers, Keyword.put(timers, name, ms))
  end

  test "confident profile fields reach the model instructions and the greeting" do
    SystemsRuntime.put_env(
      :salix_voice,
      :test_profile_decision,
      {:ok,
       %{
         "answers" => %{
           "language" => answer("es", 9_000),
           "small_talk" => answer("skip", 9_000),
           "units" => answer("metric", 6_000),
           "formality" => answer("unknown", 9_500),
           "reply_length" => answer("short", 9_000)
         }
       }}
    )

    {:ok, %{call_id: id}} = admit(%{carrier: :signal, key_id: nil})
    [call] = :pg.get_members(@pg, {:call, id})

    settle_receive({:profile_decide, _group_id, questions, opts})
    assert opts[:entrypoint] == "voice_profile"
    assert is_integer(opts[:admission_deadline])
    assert Map.has_key?(questions, "language")

    settle_receive({:fake_model, model, {:started, model_opts}})
    base = SalixVoice.CallActor.instructions()
    assert String.starts_with?(model_opts.instructions, base <> "\n\n")
    profile = String.replace_prefix(model_opts.instructions, base, "")

    # Above-threshold choices render; a low probability, unknown, or an
    # option that matches the base instructions adds nothing.
    assert profile =~ "Spanish"
    assert profile =~ "small talk"
    refute profile =~ "metric"
    refute profile =~ "tone"
    assert length(String.split(String.trim(profile), "\n- ")) == 3

    assert {:ok, ^call, _} = SalixVoice.attach(id, SystemsRuntime.Proc.self())
    emit(model, call, {:started, "profile-session"})
    settle_receive({:fake_model, ^model, {:append, :commentary, nil, greeting}})
    assert greeting =~ "Spanish"
  end

  test "a slow profile gives way to the base instructions at its deadline" do
    put_timer(:profile_ms, 100)

    SystemsRuntime.put_env(
      :salix_voice,
      :test_profile_decision,
      {:sleep, 2_000, {:ok, %{"answers" => %{}}}}
    )

    {:ok, %{call_id: id}} = admit(%{carrier: :signal, key_id: nil})
    [call] = :pg.get_members(@pg, {:call, id})
    settle_refute_receive({:fake_model, _, {:started, _}}, 50)

    settle_receive({:fake_model, model, {:started, model_opts}})
    assert model_opts.instructions == SalixVoice.CallActor.instructions()

    assert {:ok, ^call, _} = SalixVoice.attach(id, SystemsRuntime.Proc.self())
    emit(model, call, {:started, "late-profile-session"})
    settle_receive({:fake_model, ^model, {:append, :commentary, nil, greeting}})
    assert greeting =~ "English"
  end

  test "credits exhausted after admission stop the call before model startup" do
    put_timer(:profile_ms, 1_000)

    SystemsRuntime.put_env(
      :salix_voice,
      :test_profile_decision,
      {:sleep, 200, {:ok, %{"answers" => %{}}}}
    )

    {:ok, %{call_id: id}} = admit(%{carrier: :signal, key_id: nil})
    call = id |> SalixVoice.whereis() |> watch()
    assert {:ok, ^call, _} = SalixVoice.attach(id, SystemsRuntime.Proc.self())
    settle_receive({:profile_decide, _, _, _})

    SystemsRuntime.put_env(
      :salix_voice,
      :test_admission,
      {:error,
       {:billing_unavailable,
        struct!(BillingCore.FeeControl.Decision, allowed?: false, reason: "insufficient_credits")}}
    )

    await_end(call, :billing_unavailable)
    settle_refute_receive({:fake_model, _, {:started, _}}, 20)
  end

  test "a call that ends while its profile is pending never starts the model" do
    put_timer(:profile_ms, 5_000)

    SystemsRuntime.put_env(
      :salix_voice,
      :test_profile_decision,
      {:sleep, 2_000, {:ok, %{"answers" => %{}}}}
    )

    {:ok, %{call_id: id}} = admit(%{carrier: :signal, key_id: nil})
    [call] = :pg.get_members(@pg, {:call, id})
    watch(call)
    assert {:ok, ^call, _} = SalixVoice.attach(id, SystemsRuntime.Proc.self())
    settle_receive({:profile_decide, _, _, _})

    SystemsRuntime.Proc.send(call, {:voice_carrier, :hangup, :normal})
    await_end(call, :caller_hangup)
    settle_refute_receive({:fake_model, _, {:started, _}}, 100)
  end

  test "the Router is not woken when a call starts, and can still speak first" do
    {:ok, %{call_id: id}} = admit(%{carrier: :signal, key_id: nil})
    [call] = :pg.get_members(@pg, {:call, id})
    settle_receive({:fake_model, model, {:started, _}})
    assert {:ok, ^call, info} = SalixVoice.attach(id, SystemsRuntime.Proc.self())
    emit(model, call, {:started, "sess_start"})
    settle_receive({:fake_model, ^model, {:append, :commentary, nil, _greeting}})

    # No Router input until the caller asks for something.
    settle_refute_receive({:ingress, _, _, _, _, _}, 100)

    assert {:ok, %{"delivered" => true, "delegation_id" => nil}} =
             provider(call, :say, info, %{"text" => "Your build finished."})

    settle_receive({:fake_model, ^model, {:append, :commentary, nil, "Your build finished."}})
  end

  test "the Router gets one call-end input with the reason and unanswered requests" do
    {call, info, model} = live_call()
    emit(model, call, {:delegation, "dlg_open", 500})
    settle_receive({:ingress, _, _, %{"event_type" => "voice.delegation"}, _, _})

    SystemsRuntime.Proc.send(call, {:voice_carrier, :hangup, :normal})
    await_end(call, :caller_hangup)

    settle_receive({:ingress, group_id, content, metadata, source_id, opts})
    assert group_id == info.group_id
    assert source_id == "im_provider:voice:conn_voice:#{info.call_id}:end"
    assert opts[:session_name] == "Voice call"
    assert content =~ "the caller hung up (reason caller_hangup)"
    assert content =~ "One caller request was still unanswered."
    # Only a call that speaks as the Router hands over what was said.
    refute content =~ "What was said"

    assert %{"event_type" => "voice.call_ended", "chat_id" => chat_id} = metadata
    assert chat_id == info.call_id
    refute Map.has_key?(metadata, "message_id")
    settle_refute_receive({:ingress, _, _, _, _, _}, 50)
  end

  describe "a Group with Router calls" do
    setup do
      SystemsRuntime.put_env(:salix_voice, :test_preferences, %{
        "voice" => %{"kind" => "custom"},
        "custom_voice" => %{"id" => "voice_dot", "name" => "Dot", "description" => "Warm"},
        "router_calls" => true
      })

      on_exit(fn ->
        SystemsRuntime.delete_env(:salix_voice, :test_preferences)
        SystemsRuntime.delete_env(:salix_voice, :test_persona)
      end)
    end

    test "the call speaks as the Router with its voice, persona, notes and history" do
      SystemsRuntime.put_env(
        :salix_voice,
        :test_persona,
        {:ok,
         %{
           name: "Dot",
           agent_id: "agt_dot",
           tenant_id: "ten_1",
           persona: "You are cheerful and call the user boss.",
           notes: "The user lives in Beijing.",
           sections: [{"Tasks running now", "- Fix the login timeout (running)"}],
           input: [
             %{"role" => "user", "text" => "Book the dentist for Friday."},
             %{"role" => "assistant", "text" => "Booked for 3 pm."}
           ]
         }}
      )

      {:ok, %{call_id: id}} = admit(%{carrier: :signal, key_id: nil})
      [call] = :pg.get_members(@pg, {:call, id})
      watch(call)

      settle_receive({:persona_resolve, _group_id})
      settle_receive({:fake_model, model, {:started, model_opts}})

      # The Router's identity replaces the caller profile.
      settle_refute_receive({:profile_decide, _, _, _}, 20)

      assert model_opts.voice == %{"id" => "voice_dot"}

      # The history, then the greeting the session opens with.
      assert [
               %{"role" => "user"},
               %{"role" => "assistant", "text" => "Booked for 3 pm."},
               %{"role" => "developer", "text" => opening}
             ] = model_opts.input

      assert opening =~ "as Dot"

      assert model_opts.instructions =~ "You are Dot"
      assert model_opts.instructions =~ "call the user boss"
      assert model_opts.instructions =~ "lives in Beijing"
      assert model_opts.instructions =~ "Fix the login timeout"
      assert model_opts.instructions =~ "delegate it"
      refute model_opts.instructions =~ "voice of the Comma assistant"

      assert {:ok, ^call, info} = SalixVoice.attach(id, SystemsRuntime.Proc.self())
      # The client shows the Router's name from the start.
      assert info.agent_name == "Dot"
      assert info.router_call == true
      emit(model, call, {:started, "router-session"})
      settle_receive({:fake_model, ^model, {:append, :commentary, nil, greeting}})
      assert greeting =~ "as Dot"

      emit(model, call, {:input_transcript, "How was", true, 100})
      emit(model, call, {:input_transcript, "my week?", true, 400})
      emit(model, call, {:output_transcript, "Busy, boss!", true})
      SystemsRuntime.Proc.send(call, {:voice_carrier, :hangup, :normal})
      await_end(call, :caller_hangup)

      # The transcript is archived to the Router's VFS before the call-end
      # input, which names it.
      settle_receive({:archive_call, "agt_dot", _group, "ten_1", path, markdown})
      assert path =~ ~r"^/memory/calls/\d{4}-\d{2}-\d{2}-#{id}\.md$"
      assert markdown =~ "**Caller:** How was my week?"
      assert markdown =~ "**Dot:** Busy, boss!"

      # The Router remembers the call like a chat.
      settle_receive({:ingress, _, content, %{"event_type" => "voice.call_ended"}, _, _})
      assert content =~ "Caller: How was my week?\nYou: Busy, boss!"
      assert content =~ "saved at #{path}"
      assert content =~ "/memory/"
    end

    test "a failed archive leaves the path out of the call-end input" do
      SystemsRuntime.put_env(:salix_voice, :test_archive_result, {:error, :unavailable})
      on_exit(fn -> SystemsRuntime.delete_env(:salix_voice, :test_archive_result) end)

      SystemsRuntime.put_env(
        :salix_voice,
        :test_persona,
        {:ok, %{name: "Dot", agent_id: "agt_dot", persona: nil, notes: nil, input: []}}
      )

      {call, _info, model} = live_call()
      emit(model, call, {:input_transcript, "Remember I like tea.", true, 100})
      emit(model, call, {:output_transcript, "Noted.", true})
      SystemsRuntime.Proc.send(call, {:voice_carrier, :hangup, :normal})
      await_end(call, :caller_hangup)

      settle_receive({:archive_call, "agt_dot", _, _, _path, _markdown})
      settle_receive({:ingress, _, content, %{"event_type" => "voice.call_ended"}, _, _})
      refute content =~ "saved at"
      assert content =~ "Caller: Remember I like tea."
    end

    test "the Router's identity holds when its context is late" do
      put_timer(:profile_ms, 300)

      SystemsRuntime.put_env(:salix_voice, :test_persona_identity, %{
        name: "Dot",
        agent_id: "agt_dot",
        tenant_id: "ten_1",
        persona: "Call the user boss.",
        notes: nil,
        sections: [],
        input: []
      })

      SystemsRuntime.put_env(:salix_voice, :test_persona_sleep_ms, 5_000)

      on_exit(fn ->
        SystemsRuntime.delete_env(:salix_voice, :test_persona_identity)
        SystemsRuntime.delete_env(:salix_voice, :test_persona_sleep_ms)
      end)

      handler = attach_profile_telemetry()
      {:ok, %{call_id: id}} = admit()
      [call] = :pg.get_members(@pg, {:call, id})
      assert {:ok, ^call, info} = SalixVoice.attach(id, SystemsRuntime.Proc.self())

      # The identity reaches the client in `session.started` or right after it.
      if info.agent_name != "Dot", do: settle_receive({:voice_call, :identity, "Dot", true})

      # The model starts at the profile deadline, as the Router, not as Comma.
      settle_receive({:fake_model, model, {:started, model_opts}})
      assert model_opts.instructions =~ "You are Dot"
      assert model_opts.instructions =~ "Call the user boss."
      refute model_opts.instructions =~ "voice of the Comma assistant"
      settle_receive({:profile_telemetry, "persona_partial"})
      :telemetry.detach(handler)

      emit(model, call, {:started, "partial-session"})
      settle_receive({:fake_model, ^model, {:append, :commentary, nil, greeting}})
      assert greeting =~ "as Dot"
    end

    test "a socket attached before the profile decides gets no name until it is known" do
      SystemsRuntime.put_env(:salix_voice, :test_persona_sleep_ms, 200)

      SystemsRuntime.put_env(
        :salix_voice,
        :test_persona,
        {:ok, %{name: "Dot", agent_id: "agt_dot", persona: nil, notes: nil, input: []}}
      )

      on_exit(fn -> SystemsRuntime.delete_env(:salix_voice, :test_persona_sleep_ms) end)
      {:ok, %{call_id: id}} = admit()
      [call] = :pg.get_members(@pg, {:call, id})

      # The client keeps the name it shows: never "Comma" before "Dot".
      assert {:ok, ^call, info} = SalixVoice.attach(id, SystemsRuntime.Proc.self())
      assert info.agent_name == nil
      assert info.router_call == nil
      settle_receive({:voice_call, :identity, "Dot", true})
      refute_received {:voice_call, :identity, "Comma", _}
    end

    test "a call that cannot speak as the Router names Comma once that is decided" do
      SystemsRuntime.put_env(:salix_voice, :test_persona_sleep_ms, 200)
      on_exit(fn -> SystemsRuntime.delete_env(:salix_voice, :test_persona_sleep_ms) end)
      {:ok, %{call_id: id}} = admit()
      [call] = :pg.get_members(@pg, {:call, id})

      assert {:ok, ^call, info} = SalixVoice.attach(id, SystemsRuntime.Proc.self())
      assert info.agent_name == nil
      settle_receive({:voice_call, :identity, "Comma", false})

      # A socket that comes later gets the decided name at once.
      assert {:ok, ^call, resumed} =
               SalixVoice.resume(info.resume_token, SystemsRuntime.Proc.self(),
                 group_id: info.group_id,
                 key_id: "key_1",
                 audio_format: info.audio_format
               )

      assert resumed.agent_name == "Comma"
      assert resumed.router_call == false
    end

    test "a failed context read after the Router's identity still speaks as the Router" do
      SystemsRuntime.put_env(:salix_voice, :test_persona_identity, %{
        name: "Dot",
        agent_id: "agt_dot",
        tenant_id: "ten_1",
        persona: nil,
        notes: nil,
        sections: [],
        input: []
      })

      SystemsRuntime.put_env(:salix_voice, :test_persona, {:error, "router_unavailable"})
      on_exit(fn -> SystemsRuntime.delete_env(:salix_voice, :test_persona_identity) end)

      handler = attach_profile_telemetry()
      {:ok, %{call_id: _id}} = admit()
      settle_receive({:fake_model, _model, {:started, model_opts}})
      assert model_opts.instructions =~ "You are Dot"
      refute model_opts.instructions =~ "voice of the Comma assistant"
      settle_receive({:profile_telemetry, "persona_partial"})
      :telemetry.detach(handler)
    end

    test "without the Router's identity the call starts with the base instructions" do
      {:ok, %{call_id: _id}} = admit(%{carrier: :signal, key_id: nil})
      settle_receive({:persona_resolve, _group_id})
      settle_receive({:fake_model, _model, {:started, model_opts}})
      assert model_opts.instructions == SalixVoice.CallActor.instructions()
      assert [%{"role" => "developer", "text" => "Greet the caller now" <> _}] = model_opts.input
      assert model_opts.voice == %{"id" => "voice_dot"}
    end

    test "a Signal group call keeps its voice but never speaks as the Router" do
      {:ok, %{call_id: id}} =
        admit(%{
          carrier: :signal,
          key_id: nil,
          key_name: nil,
          principal: nil,
          caller: %{"kind" => "signal_group", "value" => "grp-signal-1"}
        })

      [call] = :pg.get_members(@pg, {:call, id})
      watch(call)

      settle_receive({:fake_model, model, {:started, model_opts}})
      settle_refute_receive({:persona_resolve, _}, 20)
      assert model_opts.voice == %{"id" => "voice_dot"}
      assert model_opts.instructions == SalixVoice.CallActor.instructions()
      assert [%{"role" => "developer", "text" => "Greet the caller now" <> _}] = model_opts.input

      assert {:ok, ^call, _info} = SalixVoice.attach(id, SystemsRuntime.Proc.self())
      emit(model, call, {:started, "group-session"})
      emit(model, call, {:input_transcript, "Read me the notes.", true, 100})
      SystemsRuntime.Proc.send(call, {:voice_carrier, :hangup, :normal})
      await_end(call, :caller_hangup)

      # The group's words are not handed to the Router as its own conversation.
      settle_receive({:ingress, _, content, metadata, _, _})
      assert metadata["event_type"] == "voice.call_ended"
      assert metadata["voice_carrier"] == "signal"
      assert metadata["voice_caller_kind"] == "signal_group"
      refute content =~ "What was said"
    end
  end

  test "a call that never became ready sends the Router nothing" do
    {:ok, %{call_id: id}} = admit()
    [call] = :pg.get_members(@pg, {:call, id})
    watch(call)
    assert {:ok, ^call, _} = SalixVoice.attach(id, SystemsRuntime.Proc.self())
    SystemsRuntime.Proc.send(call, {:voice_carrier, :hangup, :normal})
    await_end(call, :caller_hangup)
    settle_refute_receive({:ingress, _, _, _, _, _}, 100)
  end

  test "caller audio before the model starts keeps the newest 2 s, then flows both ways" do
    {call, _info, model} = live_call(%{}, start_model: false)

    # 30 frames of 100 ms (800 bytes of mu-law) before the model is ready.
    for i <- 1..30,
        do: SystemsRuntime.Proc.send(call, {:voice_carrier, :audio, :binary.copy(<<i>>, 800)})

    _ = :sys.get_state(call, :infinity)
    refute_received {:fake_model, ^model, {:audio, _}}

    Fake.emit(model, {:started, "sess_1"})

    for i <- 11..30 do
      frame = :binary.copy(<<i>>, 800)
      settle_receive({:fake_model, ^model, {:audio, ^frame}})
    end

    refute_received {:fake_model, ^model, {:audio, _}}

    SystemsRuntime.Proc.send(call, {:voice_carrier, :audio, <<99>>})
    settle_receive({:fake_model, ^model, {:audio, <<99>>}})

    Fake.emit(model, {:audio, <<1, 2, 3>>})
    settle_receive({:voice_call, :audio, <<1, 2, 3>>})

    Fake.emit(model, :speech_started)
    settle_receive({:voice_call, :clear})

    Fake.emit(model, {:input_transcript, "Hello", true, 100})
    settle_receive({:voice_call, :transcript, :caller, "Hello", true})
    Fake.emit(model, {:output_transcript, "Hi there.", true})
    settle_receive({:voice_call, :transcript, :agent, "Hi there.", true})
  end

  test "a delegation becomes Router provider input with the caller's words up to its offset" do
    {call, info, model} = live_call()

    Fake.emit(model, {:output_transcript, "Hello, how can I help? ", true})
    Fake.emit(model, {:output_transcript, "Tell me more.", true})
    Fake.emit(model, {:input_transcript, "What's the weather", true, 1_000})
    Fake.emit(model, {:input_transcript, "in Paris?", true, 1_400})
    Fake.emit(model, {:input_transcript, "Also book", true, 3_000})
    Fake.emit(model, {:delegation, "dlg_1", 2_000})

    settle_receive({:ingress, group_id, content, metadata, source_id, opts})
    assert group_id == info.group_id
    assert source_id == "im_provider:voice:conn_voice:#{info.call_id}:dlg_1"
    assert opts[:trusted_source_text] == "What's the weather in Paris?"
    assert opts[:session_name] == "Voice call"
    assert content =~ "What's the weather in Paris?"
    # The newest turns of the call come with it, without the request's own
    # words a second time or words of a later request.
    assert content =~ "Voice assistant: Hello, how can I help? Tell me more.\nAnswer with"
    assert length(String.split(content, "What's the weather in Paris?")) == 2

    refute content =~ "Also book"

    assert %{
             "provider" => "voice",
             "connect_id" => "conn_voice",
             "chat_id" => chat_id,
             "chat_type" => "private",
             "message_id" => "dlg_1",
             "from_user_id" => "api_key:key_1",
             "from_username" => "Ada",
             "event_type" => "voice.delegation",
             "event_id" => "dlg_1",
             "source_actor_type" => "provider_system",
             "voice_carrier" => "websocket",
             "voice_caller_kind" => "api_key",
             "api_key_id" => "key_1",
             "api_key_name" => "Desk phone",
             "api_key_principal" => "api_key|key_1|comma_user|usr_creator",
             "source_sent_at_ms" => sent_at
           } = metadata

    assert chat_id == info.call_id
    assert is_integer(sent_at)

    assert {:ok, "usr_creator"} =
             SalixStore.VoiceDevicePolicy.authorize_origins(%{
               trusted_origins: [%{"provider" => "voice", "provider_context" => metadata}]
             })

    # The next delegation carries only the words after the previous one.
    Fake.emit(model, {:delegation, "dlg_2", 4_000})
    settle_receive({:ingress, _, _content, _, _, opts})
    assert opts[:trusted_source_text] == "Also book"

    # Call-end metadata carries the same carrier/caller/principal facts.
    SystemsRuntime.Proc.send(call, {:voice_carrier, :hangup, :normal})
    await_end(call, :caller_hangup)
    settle_receive({:ingress, _, _, end_metadata, _, _})
    assert end_metadata["event_type"] == "voice.call_ended"
    assert end_metadata["voice_carrier"] == "websocket"
    assert end_metadata["voice_caller_kind"] == "api_key"
    assert end_metadata["api_key_principal"] == "api_key|key_1|comma_user|usr_creator"

    assert {:ok, "usr_creator"} =
             SalixStore.VoiceDevicePolicy.authorize_origins(%{
               trusted_origins: [%{"provider" => "voice", "provider_context" => end_metadata}]
             })
  end

  test "voice.say speaks through commentary in chunks and answers the oldest delegation" do
    {call, info, model} = live_call()
    emit(model, call, {:delegation, "dlg_1", 500})
    emit(model, call, {:delegation, "dlg_2", 900})
    settle_receive({:ingress, _, _, _, _, _})
    settle_receive({:ingress, _, _, _, _, _})

    sentence = String.duplicate("word ", 60) |> String.trim() |> Kernel.<>(".")
    long = Enum.map_join(1..8, " ", fn _ -> sentence end)

    assert {:ok, %{"delivered" => true, "chunks" => chunks, "delegation_id" => "dlg_1"}} =
             provider(call, :say, info, %{"text" => long})

    assert chunks > 1

    appended =
      for _ <- 1..chunks do
        settle_receive({:fake_model, ^model, {:append, :commentary, "dlg_1", text}})
        assert String.length(text) <= 1_800
        text
      end

    assert Enum.join(appended, " ") == long

    assert {:ok, %{"delegation_id" => "dlg_2", "chunks" => 1}} =
             provider(call, :say, info, %{"text" => "Paris is sunny."})

    settle_receive({:fake_model, ^model, {:append, :commentary, "dlg_2", "Paris is sunny."}})

    assert {:ok, %{"delegation_id" => "dlg_2"}} =
             provider(call, :say, info, %{"text" => "Anything else?", "delegation_id" => "dlg_2"})

    assert {:ok, %{"chunks" => 1}} =
             provider(call, :note, info, %{"text" => "Checking the calendar."})

    settle_receive({:fake_model, ^model, {:append, :thinking, nil, "Checking the calendar."}})
  end

  test "provider calls for another Group or connect are forbidden; bad input is rejected" do
    {call, info, model} = live_call()
    emit(model, call, {:delegation, "dlg_1", 500})
    settle_receive({:ingress, _, _, _, _, _})

    assert {:error, :forbidden} =
             GenServer.call(
               call,
               {:voice_provider, :say,
                request(info, %{"group_id" => "grp_other", "text" => "hi"})},
               :infinity
             )

    assert {:error, :forbidden} =
             GenServer.call(
               call,
               {:voice_provider, :say,
                request(info, %{"connect_id" => "conn_other", "text" => "hi"})},
               :infinity
             )

    assert {:error, {:bad_request, _}} = provider(call, :say, info, %{"text" => "  "})

    assert {:error, {:bad_request, _}} =
             provider(call, :say, info, %{"text" => "hi", "delegation_id" => "dlg_x"})

    assert {:error, {:bad_request, _}} = provider(call, :transfer, info, %{"text" => "hi"})
    refute_received {:fake_model, ^model, {:append, _, _, _}}
  end

  describe "voice.present_file" do
    defp present(call, info, device_id, extra \\ %{}) do
      provider(
        call,
        :present_file,
        info,
        Map.merge(
          %{
            "device_id" => device_id,
            "path" => "/Users/lin/Desktop/a.zip",
            "caller_user_id" => "usr_creator"
          },
          extra
        )
      )
    end

    test "the desktop that holds the file gets call.file cards; the Router learns the device" do
      {call, info, model} = live_call(%{local_device_id: "dev_mac"})

      assert {:ok, %{"ok" => true, "presented" => "desktop_card", "delivery_id" => "vf_1"}} =
               present(call, info, "dev_mac", %{"label" => "a.zip"})

      settle_receive(
        {:voice_call, :file,
         %{id: "vf_1", device_id: "dev_mac", path: "/Users/lin/Desktop/a.zip", label: "a.zip"}}
      )

      assert {:ok, %{"delivery_id" => "vf_2"}} = present(call, info, "dev_mac")
      settle_receive({:voice_call, :file, %{id: "vf_2"} = file})
      assert file.label == nil

      emit(model, call, {:delegation, "dlg_1", 500})
      settle_receive({:ingress, _, _, %{"voice_local_device_id" => "dev_mac"}, _, _})
    end

    test "a call on another device never gets call.file: phone, remote screen, another Mac" do
      # An iOS call, plain and viewing the Mac's screen in Quick CUA.
      {call, info, _model} = live_call()

      assert {:ok, %{"ok" => false, "presented" => "different_device", "message" => message}} =
               present(call, info, "dev_mac")

      assert message =~ "env.copy"

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_mode, %{mode: :cua, device_id: "dev_mac"},
         SystemsRuntime.Proc.self()}
      )

      settle_receive({:voice_call, :call_mode, :cua, "dev_mac"})
      assert {:ok, %{"presented" => "different_device"}} = present(call, info, "dev_mac")
      SystemsRuntime.Proc.send(call, {:voice_carrier, :hangup, :normal})
      await_end(call, :caller_hangup)

      # Mac B asks for a file of Mac A.
      {call, info, _model} = live_call(%{local_device_id: "dev_b"})
      assert {:ok, %{"presented" => "different_device"}} = present(call, info, "dev_a")
      refute_received {:voice_call, :file, _}
    end

    test "only the call's own authenticated Comma app user may present a file" do
      {call, info, _model} = live_call(%{local_device_id: "dev_mac"})

      for user <- ["usr_other", nil, ""] do
        assert {:error, :voice_device_access_denied} =
                 present(call, info, "dev_mac", %{"caller_user_id" => user})
      end

      SystemsRuntime.Proc.send(call, {:voice_carrier, :hangup, :normal})
      await_end(call, :caller_hangup)

      {call, info, _model} = live_call(%{local_device_id: "dev_mac", principal: nil})
      assert {:error, :voice_device_access_denied} = present(call, info, "dev_mac")
      refute_received {:voice_call, :file, _}
    end

    test "a resume replays the newest 8 cards only to the device that holds them" do
      {call, info, _model} = live_call(%{local_device_id: "dev_mac"})
      opts = [group_id: info.group_id, key_id: "key_1", audio_format: :pcmu_8k]
      for _ <- 1..9, do: {:ok, %{"ok" => true}} = present(call, info, "dev_mac")

      assert_files = fn range ->
        for n <- range do
          id = "vf_#{n}"
          settle_receive({:voice_call, :file, %{id: ^id}})
        end
      end

      assert_files.(1..9)

      # A resume without local_device_id keeps the call's device.
      assert {:ok, ^call, _} =
               SalixVoice.resume(info.resume_token, SystemsRuntime.Proc.self(), opts)

      assert_files.(2..9)
      refute_received {:voice_call, :file, _}

      assert {:ok, ^call, _} =
               SalixVoice.resume(
                 info.resume_token,
                 SystemsRuntime.Proc.self(),
                 Keyword.put(opts, :local_device_id, "dev_other")
               )

      _ = :sys.get_state(call, :infinity)
      refute_received {:voice_call, :file, _}
      assert {:ok, %{"presented" => "different_device"}} = present(call, info, "dev_mac")
    end

    test "a call moved A -> B -> A replays only the cards of the device it is on" do
      {call, info, _model} = live_call(%{local_device_id: "dev_a"})
      opts = [group_id: info.group_id, key_id: "key_1", audio_format: :pcmu_8k]

      resume =
        &SalixVoice.resume(
          info.resume_token,
          SystemsRuntime.Proc.self(),
          Keyword.put(opts, :local_device_id, &1)
        )

      assert {:ok, %{"delivery_id" => "vf_1"}} = present(call, info, "dev_a")
      settle_receive({:voice_call, :file, %{id: "vf_1"}})

      assert {:ok, ^call, _} = resume.("dev_b")
      assert {:ok, %{"delivery_id" => "vf_2"}} = present(call, info, "dev_b")
      settle_receive({:voice_call, :file, %{id: "vf_2", device_id: "dev_b"}})
      assert {:ok, ^call, _} = resume.("dev_b")
      settle_receive({:voice_call, :file, %{id: "vf_2"}})
      refute_received {:voice_call, :file, _}

      assert {:ok, ^call, _} = resume.("dev_a")
      settle_receive({:voice_call, :file, %{id: "vf_1", device_id: "dev_a"}})
      _ = :sys.get_state(call, :infinity)
      refute_received {:voice_call, :file, _}
    end
  end

  test "an unanswered delegation gets one thinking update and one spoken apology" do
    SystemsRuntime.put_env(:salix_voice, :timers,
      delegation_settle_ms: 10,
      progress_thinking_ms: 60,
      progress_apology_ms: 150,
      model_close_wait_ms: 300
    )

    {call, info, model} = live_call()
    emit(model, call, {:delegation, "dlg_slow", 500})
    emit(model, call, {:delegation, "dlg_fast", 700})

    assert {:ok, %{"delegation_id" => "dlg_slow"}} =
             provider(call, :say, info, %{"text" => "Done.", "delegation_id" => "dlg_slow"})

    settle_receive({:fake_model, ^model, {:append, :commentary, "dlg_slow", "Done."}})

    settle_receive(
      {:fake_model, ^model,
       {:append, :thinking, "dlg_fast", "The assistant is still working on it."}}
    )

    settle_receive({:fake_model, ^model, {:append, :commentary, "dlg_fast", "Sorry" <> _}})
    SystemsClock.sleep(200)
    refute_received {:fake_model, ^model, {:append, _, "dlg_slow", "The assistant" <> _}}
    refute_received {:fake_model, ^model, {:append, _, _, _}}
  end

  test "the client sees the call's state and each request's progress with its Task" do
    {call, info, model} = live_call()
    settle_receive({:voice_call, :state, :listening})

    # 100 ms of mu-law: speaking until it has played.
    emit(model, call, {:audio, :binary.copy(<<0>>, 800)})
    settle_receive({:voice_call, :state, :speaking})
    settle_receive({:voice_call, :state, :listening})

    emit(model, call, {:delegation, "dlg_1", 500})

    settle_receive(
      {:voice_call, :delegation, %{delegation_id: "dlg_1", status: "started", summary: nil}}
    )

    settle_receive({:voice_call, :state, :thinking})

    assert {:ok, _} =
             provider(call, :note, info, %{
               "text" => "Checking the build logs.",
               "delegation_id" => "dlg_1",
               "task_id" => "tsk_1",
               "task_title" => "Fix the login timeout"
             })

    settle_receive(
      {:voice_call, :delegation,
       %{
         delegation_id: "dlg_1",
         status: "progress",
         summary: "Checking the build logs.",
         task_id: "tsk_1",
         task_title: "Fix the login timeout"
       }}
    )

    settle_receive({:voice_call, :state, :working})

    assert {:ok, %{"delegation_id" => "dlg_1"}} =
             provider(call, :say, info, %{"text" => "A Task is fixing it now."})

    settle_receive(
      {:voice_call, :delegation,
       %{delegation_id: "dlg_1", status: "done", task_id: "tsk_1", summary: "A Task" <> _}}
    )

    settle_receive({:voice_call, :state, :listening})

    # A request the Router cannot take fails visibly.
    SystemsRuntime.put_env(:salix_voice, :test_ingress_result, {:error, :router_unavailable})
    on_exit(fn -> SystemsRuntime.delete_env(:salix_voice, :test_ingress_result) end)
    emit(model, call, {:delegation, "dlg_2", 900})
    settle_receive({:voice_call, :delegation, %{delegation_id: "dlg_2", status: "failed"}})
    settle_receive({:voice_call, :state, :listening})
  end

  test "a lost WebSocket keeps the call for the resume window, and its resume token takes it back" do
    {call, info, model} = live_call()
    token = info.resume_token
    assert String.starts_with?(token, info.call_id <> ".")
    opts = [group_id: info.group_id, key_id: "key_1", audio_format: :pcmu_8k]

    SystemsRuntime.Proc.send(call, {:voice_carrier, :disconnected, SystemsRuntime.Proc.self()})
    emit(model, call, {:audio, <<1, 2, 3>>})
    refute_received {:voice_call, :audio, <<1, 2, 3>>}
    refute_received {:fake_model, ^model, :close}

    # Only the call's own token, Group, key and format resume it.
    assert {:error, :resume_expired} =
             SalixVoice.resume(info.call_id <> ".forged", SystemsRuntime.Proc.self(), opts)

    assert {:error, :resume_expired} =
             SalixVoice.resume(
               token,
               SystemsRuntime.Proc.self(),
               Keyword.put(opts, :key_id, "key_2")
             )

    assert {:error, :resume_expired} =
             SalixVoice.resume(
               token,
               SystemsRuntime.Proc.self(),
               Keyword.put(opts, :group_id, "grp_x")
             )

    assert {:ok, ^call, resumed} = SalixVoice.resume(token, SystemsRuntime.Proc.self(), opts)
    assert resumed.resumed == true
    assert resumed.call_id == info.call_id

    # The same model session goes on: no new model, no new greeting.
    emit(model, call, {:audio, <<4, 5, 6>>})
    settle_receive({:voice_call, :audio, <<4, 5, 6>>})
    refute_received {:fake_model, _, {:started, _}}
    refute_received {:fake_model, ^model, {:append, :commentary, nil, _}}

    # A second resume replaces the attached socket, which is told so.
    other = SystemsRuntime.Proc.spawn(fn -> SystemsClock.sleep(:infinity) end)
    assert {:ok, ^call, _} = SalixVoice.resume(token, other, opts)
    settle_receive({:voice_call, :replaced})
  end

  test "a call waiting for a resume does not hold its Group: a new call ends it" do
    {call, info, _model} = live_call()
    opts = [group_id: info.group_id, key_id: "key_1", audio_format: :pcmu_8k]
    assert SalixVoice.group_busy?(info.group_id)

    SystemsRuntime.Proc.send(call, {:voice_carrier, :disconnected, SystemsRuntime.Proc.self()})
    _ = :sys.get_state(call, :infinity)
    refute SalixVoice.group_busy?(info.group_id)

    # The caller dials again without the token: the new call is admitted and
    # the waiting one ends.
    assert {:ok, %{call_id: new_id}} = admit(%{group_id: info.group_id})
    await_down(call)
    assert SalixVoice.whereis(new_id)
    assert SalixVoice.group_busy?(info.group_id)

    settle_receive({:ingress, _, content, %{"event_type" => "voice.call_ended"}, _, _})
    assert content =~ "reason busy"

    assert {:error, :resume_expired} =
             SalixVoice.resume(info.resume_token, SystemsRuntime.Proc.self(), opts)
  end

  test "a waiting call is still revoked with its Group" do
    {call, info, _model} = live_call()
    SystemsRuntime.Proc.send(call, {:voice_carrier, :disconnected, SystemsRuntime.Proc.self()})
    _ = :sys.get_state(call, :infinity)

    SalixVoice.revoke_group(info.group_id)
    await_down(call)
  end

  test "speech for the caller waits while the socket is away, and a resume replays requests" do
    {call, info, model} = live_call()
    opts = [group_id: info.group_id, key_id: "key_1", audio_format: :pcmu_8k]
    emit(model, call, {:delegation, "dlg_1", 500})
    settle_receive({:voice_call, :delegation, %{delegation_id: "dlg_1", status: "started"}})
    emit(model, call, {:delegation, "dlg_2", 900})
    settle_receive({:voice_call, :delegation, %{delegation_id: "dlg_2", status: "started"}})

    SystemsRuntime.Proc.send(call, {:voice_carrier, :disconnected, SystemsRuntime.Proc.self()})
    _ = :sys.get_state(call, :infinity)

    assert {:ok, _} =
             provider(call, :say, info, %{"text" => "It is sunny.", "delegation_id" => "dlg_1"})

    # Nobody would hear it: the model gets it only after the resume.
    settle_refute_receive({:fake_model, ^model, {:append, :commentary, "dlg_1", _}}, 50)
    refute_received {:voice_call, :delegation, _}

    assert {:ok, ^call, _} =
             SalixVoice.resume(info.resume_token, SystemsRuntime.Proc.self(), opts)

    settle_receive({:fake_model, ^model, {:append, :commentary, "dlg_1", "It is sunny."}})

    # The answer given while away and the open request reach the new socket.
    settle_receive(
      {:voice_call, :delegation,
       %{delegation_id: "dlg_1", status: "done", summary: "It is sunny."}}
    )

    settle_receive({:voice_call, :delegation, %{delegation_id: "dlg_2", status: "started"}})
  end

  test "a resume that replaces a socket still attached replays requests finished meanwhile" do
    {call, info, model} = live_call()
    opts = [group_id: info.group_id, key_id: "key_1", audio_format: :pcmu_8k]
    emit(model, call, {:delegation, "dlg_1", 500})
    settle_receive({:voice_call, :delegation, %{delegation_id: "dlg_1", status: "started"}})

    # The network changed: the old socket is half-open, and the answer sent to
    # it never reaches the client, which resumes from a new socket.
    assert {:ok, _} =
             provider(call, :say, info, %{"text" => "It is sunny.", "delegation_id" => "dlg_1"})

    settle_receive({:voice_call, :delegation, %{delegation_id: "dlg_1", status: "done"}})

    parent = SystemsRuntime.Proc.self()

    new_socket =
      SystemsRuntime.Proc.spawn(fn ->
        Stream.repeatedly(fn ->
          receive(do: (message -> SystemsRuntime.Proc.send(parent, {:new_socket, message})))
        end)
        |> Stream.run()
      end)

    on_exit(fn -> SystemsRuntime.Proc.exit(new_socket, :kill) end)
    # The client resumes about a second later.
    SystemsClock.sleep(20)
    assert {:ok, ^call, _} = SalixVoice.resume(info.resume_token, new_socket, opts)

    settle_receive(
      {:new_socket,
       {:voice_call, :delegation,
        %{delegation_id: "dlg_1", status: "done", summary: "It is sunny."}}}
    )
  end

  test "a call.command's client_request_id is on every update of its delegation, a resume's replay too" do
    enable_router_persona()
    {call, info, _model} = live_call()
    opts = [group_id: info.group_id, key_id: "key_1", audio_format: :pcmu_8k]
    socket = SystemsRuntime.Proc.self()

    SystemsRuntime.Proc.send(
      call,
      {:voice_carrier, :call_command,
       %{text: "open calendar", device_id: "dev_mac", client_request_id: "req_a"}, socket}
    )

    # The person's words are not said back on a named request.
    settle_receive(
      {:voice_call, :delegation,
       %{delegation_id: "cmd_1", status: "started", summary: nil, client_request_id: "req_a"}}
    )

    # One without an id carries none.
    SystemsRuntime.Proc.send(
      call,
      {:voice_carrier, :call_command, %{text: "open mail", device_id: "dev_mac"}, socket}
    )

    settle_receive(
      {:voice_call, :delegation,
       %{delegation_id: "cmd_2", status: "started", client_request_id: nil}}
    )

    parent = SystemsRuntime.Proc.self()

    new_socket =
      SystemsRuntime.Proc.spawn(fn ->
        Stream.repeatedly(fn ->
          receive(do: (message -> SystemsRuntime.Proc.send(parent, {:new_socket, message})))
        end)
        |> Stream.run()
      end)

    on_exit(fn -> SystemsRuntime.Proc.exit(new_socket, :kill) end)
    assert {:ok, ^call, _} = SalixVoice.resume(info.resume_token, new_socket, opts)

    settle_receive(
      {:new_socket,
       {:voice_call, :delegation,
        %{delegation_id: "cmd_1", status: "started", client_request_id: "req_a"}}}
    )
  end

  test "a named request handed to a Task reaches the client with the Task from its start to its result" do
    enable_router_persona()
    {call, info, _model} = live_call()
    socket = SystemsRuntime.Proc.self()

    SystemsRuntime.Proc.send(
      call,
      {:voice_carrier, :call_command,
       %{text: "reply to Lin about Friday", device_id: "dev_mac", client_request_id: "req_a"},
       socket}
    )

    settle_receive(
      {:voice_call, :delegation,
       %{delegation_id: "cmd_1", status: "started", summary: nil, client_request_id: "req_a"}}
    )

    # The Router confirms the Task it started: the request is the Task's, and the client gets its id and title.
    assert {:ok, %{"delegation_id" => "cmd_1"}} =
             provider(call, :say, info, %{
               "text" => "On it.",
               "delegation_id" => "cmd_1",
               "task_id" => "tsk_1",
               "task_title" => "Lin · Friday dinner"
             })

    task = %{task_id: "tsk_1", task_title: "Lin · Friday dinner", client_request_id: "req_a"}

    settle_receive(
      {:voice_call, :delegation,
       %{delegation_id: "cmd_1", status: "progress", summary: "On it."} = update}
    )

    assert Map.take(update, Map.keys(task)) == task

    # Its steps keep the Task.
    assert {:ok, _} =
             provider(call, :note, info, %{"text" => "Writing.", "delegation_id" => "cmd_1"})

    settle_receive(
      {:voice_call, :delegation,
       %{delegation_id: "cmd_1", status: "progress", summary: "Writing."} = update}
    )

    assert Map.take(update, Map.keys(task)) == task

    # The result names the Task: the request is done, with it.
    assert {:ok, _} = provider(call, :say, info, %{"text" => "Sent.", "task_id" => "tsk_1"})

    settle_receive(
      {:voice_call, :delegation,
       %{delegation_id: "cmd_1", status: "done", summary: "Sent."} = update}
    )

    assert Map.take(update, Map.keys(task)) == task
  end

  test "requests handed to one Worker Task stay open until the Task reports, then all are done" do
    handler = attach_telemetry()
    {call, info, model} = live_call()
    emit(model, call, {:delegation, "dlg_1", 500})
    settle_receive({:voice_call, :state, :thinking})

    # A note naming the Task, then the say that confirms the Task started.
    assert {:ok, _} =
             provider(call, :note, info, %{
               "text" => "Starting a Task.",
               "delegation_id" => "dlg_1",
               "delegation_implicit" => true,
               "task_id" => "tsk_1"
             })

    settle_receive({:voice_call, :delegation, %{delegation_id: "dlg_1", status: "progress"}})

    assert {:ok, %{"delegation_id" => "dlg_1"}} =
             provider(call, :say, info, %{
               "text" => "I started a Task to fix the build.",
               "delegation_id" => "dlg_1",
               "delegation_implicit" => true,
               "task_id" => "tsk_1",
               "task_title" => "Fix the build"
             })

    settle_receive(
      {:voice_call, :delegation,
       %{
         delegation_id: "dlg_1",
         status: "progress",
         summary: "I started a Task" <> _,
         task_id: "tsk_1",
         task_title: "Fix the build"
       }}
    )

    settle_receive({:telemetry, [:salix, :voice, :delegation, :stop], _, %{outcome: "task"}})
    # The caller can go on: the call listens again.
    settle_receive({:voice_call, :state, :listening})

    # A follow-up request, given to the same Task in the Router's turn for it.
    emit(model, call, {:delegation, "dlg_2", 900})
    settle_receive({:voice_call, :delegation, %{delegation_id: "dlg_2", status: "started"}})

    assert {:ok, %{"delegation_id" => "dlg_2"}} =
             provider(call, :say, info, %{
               "text" => "I added that to the Task.",
               "delegation_id" => "dlg_2",
               "delegation_implicit" => true,
               "task_id" => "tsk_1"
             })

    settle_receive(
      {:voice_call, :delegation, %{delegation_id: "dlg_2", status: "progress", task_id: "tsk_1"}}
    )

    refute_received {:voice_call, :delegation, %{status: "done"}}

    # Another request stays open while the Task reports from a turn of its own.
    emit(model, call, {:delegation, "dlg_3", 1_300})
    settle_receive({:voice_call, :delegation, %{delegation_id: "dlg_3", status: "started"}})

    assert {:ok, %{"delegation_id" => "dlg_1"}} =
             provider(call, :say, info, %{"text" => "The build is fixed.", "task_id" => "tsk_1"})

    settle_receive(
      {:voice_call, :delegation,
       %{delegation_id: "dlg_1", status: "done", summary: "The build is fixed."}}
    )

    settle_receive(
      {:voice_call, :delegation,
       %{delegation_id: "dlg_2", status: "done", summary: "The build is fixed."}}
    )

    # A report of an unknown Task outside a request is plain speech.
    assert {:ok, %{"delegation_id" => nil}} =
             provider(call, :say, info, %{"text" => "Also done.", "task_id" => "tsk_9"})

    refute_received {:voice_call, :delegation, %{delegation_id: "dlg_3", status: "done"}}

    # At the end only dlg_3 is unanswered.
    SystemsRuntime.Proc.send(call, {:voice_carrier, :hangup, :normal})
    await_end(call, :caller_hangup)
    settle_receive({:ingress, _, content, %{"event_type" => "voice.call_ended"}, _, _})
    assert content =~ "One caller request was still unanswered."
    :telemetry.detach(handler)
  end

  test "a hangup from a replaced socket does not end the resumed call" do
    {call, info, _model} = live_call()
    opts = [group_id: info.group_id, key_id: "key_1", audio_format: :pcmu_8k]
    new_socket = SystemsRuntime.Proc.spawn(fn -> SystemsClock.sleep(:infinity) end)
    on_exit(fn -> SystemsRuntime.Proc.exit(new_socket, :kill) end)
    assert {:ok, ^call, _} = SalixVoice.resume(info.resume_token, new_socket, opts)

    old_socket = SystemsRuntime.Proc.self()
    SystemsRuntime.Proc.send(call, {:voice_carrier, :hangup, :slow_reader, old_socket})
    _ = :sys.get_state(call, :infinity)
    assert SystemsRuntime.Proc.alive?(call)

    SystemsRuntime.Proc.send(call, {:voice_carrier, :hangup, :caller_hangup, new_socket})
    await_down(call)
    settle_receive({:ingress, _, content, %{"event_type" => "voice.call_ended"}, _, _})
    assert content =~ "reason caller_hangup"
  end

  test "samples healthy playback logs and still reports new underruns immediately" do
    {call, info, _model} = live_call()

    log =
      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        for {delay, count} <- [{0, 0}, {0, 0}, {0, 1}, {29_999, 1}, {1, 1}] do
          if delay > 0, do: SystemsClock.advance(delay)

          SystemsRuntime.Proc.send(
            call,
            {:voice_carrier, :metrics, %{underruns: count, rtt_ms: 42}, :websocket}
          )

          _ = :sys.get_state(call, :infinity)
        end
      end)

    lines =
      log |> String.split("\n") |> Enum.filter(&String.contains?(&1, "voice client metrics"))

    assert [first, stall, healthy] = lines
    assert first =~ "rtt_ms=42 underruns=0"
    assert stall =~ "rtt_ms=42 underruns=1"
    assert healthy =~ "rtt_ms=42 underruns=0"
    assert Enum.all?(lines, &String.contains?(&1, "call=#{info.call_id} "))
  end

  test "client underruns count once: the metric gets what is new in each running count" do
    handler = "voice-client-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    parent = SystemsRuntime.Proc.self()

    SystemsRuntime.Telemetry.attach(
      handler,
      [:salix, :voice, :client, :underruns],
      fn _event, %{value: value}, _meta, _ ->
        SystemsRuntime.Proc.send(parent, {:underruns, value})
      end,
      nil
    )

    {call, _info, _model} = live_call()

    # Running counts 3, 3, 5, then 1 from a client that restarted its count.
    for count <- [3, 3, 5, 1] do
      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :metrics, %{underruns: count, rtt_ms: 40}, :websocket}
      )

      _ = :sys.get_state(call, :infinity)
    end

    settle_receive({:underruns, 3})
    settle_receive({:underruns, 0})
    settle_receive({:underruns, 2})
    settle_receive({:underruns, 1})
    :telemetry.detach(handler)
  end

  test "a lost WebSocket not resumed in time ends the call as a carrier error" do
    put_timer(:reconnect_grace_ms, 200)
    {call, info, _model} = live_call()

    SystemsRuntime.Proc.send(call, {:voice_carrier, :disconnected, SystemsRuntime.Proc.self()})
    await_down(call)

    settle_receive({:ingress, _, content, %{"event_type" => "voice.call_ended"}, _, _})
    assert content =~ "reason carrier_error"

    assert {:error, :resume_expired} =
             SalixVoice.resume(info.resume_token, SystemsRuntime.Proc.self(),
               group_id: info.group_id,
               key_id: "key_1",
               audio_format: :pcmu_8k
             )
  end

  test "a wait apology due while the socket is away is not spoken after the resume" do
    put_timer(:progress_apology_ms, 100)
    {call, info, model} = live_call()
    opts = [group_id: info.group_id, key_id: "key_1", audio_format: :pcmu_8k]
    emit(model, call, {:delegation, "dlg_1", 500})
    SystemsRuntime.Proc.send(call, {:voice_carrier, :disconnected, SystemsRuntime.Proc.self()})
    SystemsClock.sleep(200)
    _ = :sys.get_state(call, :infinity)

    assert {:ok, ^call, _} =
             SalixVoice.resume(info.resume_token, SystemsRuntime.Proc.self(), opts)

    settle_refute_receive({:fake_model, ^model, {:append, :commentary, "dlg_1", _}}, 100)

    # The answer still reaches the caller.
    assert {:ok, _} =
             provider(call, :say, info, %{"text" => "It is sunny.", "delegation_id" => "dlg_1"})

    settle_receive({:fake_model, ^model, {:append, :commentary, "dlg_1", "It is sunny."}})
  end

  test "a call not resumed in time tells the Router which answers the caller did not hear" do
    put_timer(:reconnect_grace_ms, 300)
    {call, info, model} = live_call()
    emit(model, call, {:delegation, "dlg_1", 500})
    emit(model, call, {:delegation, "dlg_2", 900})
    SystemsRuntime.Proc.send(call, {:voice_carrier, :disconnected, SystemsRuntime.Proc.self()})

    assert {:ok, _} =
             provider(call, :say, info, %{"text" => "It is sunny.", "delegation_id" => "dlg_1"})

    await_down(call)
    settle_receive({:ingress, _, content, %{"event_type" => "voice.call_ended"}, _, _})
    assert content =~ "One caller request was still unanswered."
    assert content =~ "The caller did not hear the answer to one request."
  end

  test "a hang-up ends the call at once, without a resume window" do
    {call, info, _model} = live_call()
    SystemsRuntime.Proc.send(call, {:voice_carrier, :hangup, :caller_hangup})
    await_end(call, :caller_hangup)

    assert {:error, :resume_expired} =
             SalixVoice.resume(info.resume_token, SystemsRuntime.Proc.self(),
               group_id: info.group_id,
               key_id: "key_1",
               audio_format: :pcmu_8k
             )
  end

  test "voice.hang_up speaks the farewell, ends the call and bills it" do
    handler = attach_telemetry()

    {call, info, model} =
      live_call(%{
        carrier: :twilio,
        carrier_call_id: "CA_hangup",
        caller: %{"kind" => "e164", "value" => "+15551234567"},
        key_id: nil
      })

    # A phone caller is a provider user identified by the E.164 number.
    emit(model, call, {:delegation, "dlg_phone", 100})
    settle_receive({:ingress, _, _, metadata, _, _})
    assert metadata["source_actor_type"] == "provider_user"
    assert metadata["from_user_id"] == "+15551234567"
    assert metadata["voice_carrier"] == "twilio"
    assert metadata["voice_caller_kind"] == "e164"
    refute Map.has_key?(metadata, "api_key_principal")

    assert {:ok, %{"ending" => true}} =
             provider(call, :hang_up, info, %{
               "text" => "Goodbye!",
               "delegation_id" => "dlg_phone"
             })

    settle_receive({:fake_model, ^model, {:append, :commentary, "dlg_phone", "Goodbye!"}})
    Fake.emit(model, {:audio, <<1>>})
    settle_receive({:voice_call, :audio, <<1>>})

    await_end(call, :agent_hangup)
    settle_receive({:fake_model, ^model, :close})

    # A call another test ended may bill after this test starts; match this one.
    settle_receive({:metered, %{source_key: "voice:twilio:CA_hangup"} = attrs})
    assert attrs.group_id == info.group_id
    assert attrs.tenant_id == "ten_1"
    assert attrs.owner_snapshot["billing_account_id"] == "ba_voice"
    assert attrs.provider == "openai"
    assert attrs.sku == "gpt-live-1.2"

    assert [
             %{component: :model_seconds, meter_unit: :second, quantity: 42},
             %{component: :carrier_seconds, meter_unit: :second, quantity: carrier_seconds}
           ] = attrs.components

    assert carrier_seconds >= 1
    # Other tests' calls may end while this handler is attached; this is the
    # only Twilio call.
    settle_receive(
      {:telemetry, [:salix, :voice, :call, :stop], %{duration: _}, %{transport: "twilio"} = meta}
    )

    assert meta == %{transport: "twilio", reason: "agent_hangup"}
    SystemsRuntime.Telemetry.detach(handler)
  end

  test "voice.hang_up without text ends at once; a late provider call finds no call" do
    {call, info, _model} = live_call()
    assert {:ok, %{"ending" => true}} = provider(call, :hang_up, info, %{})
    await_end(call, :agent_hangup)
    assert SalixVoice.whereis(info.call_id) == nil
  end

  test "one active call per Group: admission refuses a second call and a race ends the later one" do
    group_id = "grp_busy"
    {:ok, _} = admit(%{group_id: group_id})
    assert {:error, :busy} = admit(%{group_id: group_id})

    # Two calls that both passed admission: the later {started_at_ms, call_id} ends.
    settings = elem(Settings.get(), 1)

    args = fn call_id, started ->
      %{
        call_id: call_id,
        carrier: :websocket,
        tenant_id: "ten_1",
        group_id: "grp_race",
        connect_id: "conn_voice",
        caller: %{"kind" => "api_key", "value" => "key_1"},
        carrier_call_id: nil,
        audio_format: :pcmu_8k,
        settings: settings,
        started_at_ms: started
      }
    end

    {:ok, early} =
      DynamicSupervisor.start_child(
        SalixVoice.CallSupervisor,
        {SalixVoice.CallActor, args.("vc_EARLY", 1_000)}
      )

    # The later call ends once the earlier one answers its busy probe. Hold
    # the earlier call until the test monitors the later one, so the later
    # call cannot stop before the monitor is in place.
    :ok = :sys.suspend(early, :infinity)

    {:ok, late} =
      DynamicSupervisor.start_child(
        SalixVoice.CallSupervisor,
        {SalixVoice.CallActor, args.("vc_LATE", 2_000)}
      )

    watch(late)
    :ok = :sys.resume(early, :infinity)
    await_down(late)
    assert SystemsRuntime.Proc.alive?(early)
    assert :pg.get_members(@pg, {:group_call, "grp_race"}) == [early]
  end

  test "a Group call that becomes visible only after this call started still ends the later one" do
    # `:pg` propagates a remote join asynchronously. Two nodes can admit calls
    # for one Group within that window (or across a healed partition), and then
    # neither call saw the other in `get_members` at its start. `remote` stands
    # in for such a remote CallActor: it joins after this call started and
    # answers a busy probe with an earlier `{started_at_ms, call_id}`.
    {call, info, _model} = live_call()
    test = SystemsRuntime.Proc.self()
    # The monitor `live_call/0` set (see `watch/1`): the call may end and stop
    # before the test sees the probe.
    ref = Process.get({:watch, call})

    remote =
      SystemsRuntime.Proc.spawn(fn ->
        :ok = :pg.join(@pg, {:group_call, info.group_id}, SystemsRuntime.Proc.self())
        SystemsRuntime.Proc.send(test, :remote_joined)

        SystemsRuntime.Proc.receive do
          {:voice_busy_probe, pid, key} ->
            SystemsRuntime.Proc.send(test, {:remote_probed, pid, key})

            SystemsRuntime.Proc.send(
              pid,
              {:voice_busy_probe_reply, SystemsRuntime.Proc.self(), {0, "vc_REMOTE_EARLIER"}}
            )
        end

        SystemsRuntime.Proc.sleep(:infinity)
      end)

    settle_receive(:remote_joined)
    settle_receive({:remote_probed, ^call, {_started_at_ms, call_id}})
    assert call_id == info.call_id
    settle_receive({:voice_call, :end, :busy})
    settle_receive({:DOWN, ^ref, :process, ^call, reason})
    assert reason == :normal
    assert :pg.get_members(@pg, {:group_call, info.group_id}) == [remote]
    SystemsRuntime.Proc.exit(remote, :kill)
  end

  test "node cap, disabled voice and a missing model key refuse admission" do
    {:ok, _} = Settings.update(%{"max_calls_per_node" => 1})
    {:ok, _} = admit()
    assert {:error, :node_full} = admit()

    {:ok, _} = Settings.update(%{"enabled" => false})
    assert {:error, :disabled} = admit()

    {:ok, _} = Settings.update(%{"enabled" => true, "clear_secrets" => ["openai_api_key"]})
    assert {:error, :not_configured} = admit()
  end

  test "a revoked voice key plays a notice and ends the call as revoked" do
    {call, _info, model} = live_call(%{key_id: "key_revoked"})

    for pid <- :pg.get_members(@pg, {:voice_key, "key_revoked"}),
        do: SystemsRuntime.Proc.send(pid, {:voice_key_revoked, "key_revoked"})

    settle_receive({:fake_model, ^model, {:append, :instructions, nil, _notice}})
    await_end(call, :revoked)
  end

  test "an expiring voice key ends the call at its expiry" do
    expires = SystemsClock.system_time(:millisecond) + 150
    {call, _info, _model} = live_call(%{key_id: "key_expiring", key_expires_at: expires})
    await_end(call, :revoked)
  end

  test "drain tells callers the call must end, ends every local call and refuses new ones" do
    {call, _info, model} = live_call()
    {:ok, %{call_id: waiting}} = admit()

    SalixCluster.NodeLifecycle.mark_draining()
    assert {:error, :draining} = admit()

    assert :ok = SalixVoice.Drain.drain()
    settle_receive({:fake_model, ^model, {:append, :instructions, nil, _notice}})
    settle_receive({:voice_call, :end, :draining})
    refute SystemsRuntime.Proc.alive?(call)
    assert SalixVoice.whereis(waiting) == nil
  end

  test "the call deadline ends the call" do
    SystemsRuntime.put_env(:salix_voice, :timers,
      max_call_ms: 100,
      notice_max_ms: 100,
      quiet_ms: 50
    )

    handler = attach_telemetry()
    {call, _info, model} = live_call()
    settle_receive({:fake_model, ^model, {:append, :instructions, nil, _notice}})
    await_end(call, :max_duration)
    settle_receive({:telemetry, [:salix, :voice, :call, :stop], _, %{reason: "timeout"}})
    SystemsRuntime.Telemetry.detach(handler)
  end

  test "Twilio attach needs the stream token, the admitted CallSid and a single socket" do
    {:ok, %{call_id: call_id, token: token}} =
      admit(%{
        carrier: :twilio,
        carrier_call_id: "CA_attach",
        caller: %{"kind" => "e164", "value" => "+15551234567"}
      })

    assert is_binary(token)
    assert {:error, :token_required} = SalixVoice.attach(call_id, SystemsRuntime.Proc.self())

    assert {:error, :carrier_call_mismatch} =
             SalixVoice.attach(token, SystemsRuntime.Proc.self(), carrier_call_id: "CA_other")

    # A `start` frame without a callSid does not skip the binding check.
    assert {:error, :carrier_call_mismatch} = SalixVoice.attach(token, SystemsRuntime.Proc.self())

    assert {:ok, _call, info} =
             SalixVoice.attach(token, SystemsRuntime.Proc.self(), carrier_call_id: "CA_attach")

    assert info.carrier_call_id == "CA_attach"

    other = SystemsRuntime.Proc.spawn(fn -> SystemsRuntime.Proc.sleep(:infinity) end)

    assert {:error, :already_attached} =
             SalixVoice.attach(token, other, carrier_call_id: "CA_attach")

    assert {:error, :invalid_token} = SalixVoice.attach("forged.token", other)
  end

  test "a call whose carrier never attaches ends; a lost socket ends the call after its resume window" do
    SystemsRuntime.put_env(:salix_voice, :timers,
      attach_websocket_ms: 100,
      model_close_wait_ms: 100,
      reconnect_grace_ms: 100
    )

    {:ok, %{call_id: call_id}} = admit()
    call = watch(SalixVoice.whereis(call_id))
    await_down(call)

    {:ok, %{call_id: call_id}} = admit()

    socket =
      SystemsRuntime.Proc.spawn(fn ->
        SystemsRuntime.Proc.receive(do: (:stop -> exit(:crash)))
      end)

    {:ok, call, _info} = SalixVoice.attach(call_id, socket)
    watch(call)
    handler = attach_telemetry()
    SystemsRuntime.Proc.send(socket, :stop)
    await_down(call)
    settle_receive({:telemetry, [:salix, :voice, :call, :stop], _, %{reason: "carrier_error"}})
    SystemsRuntime.Telemetry.detach(handler)
  end

  test "a stale attach timeout does not end an attached call" do
    {call, _info, _model} = live_call()

    # The timer fired just before the attach cancelled it.
    SystemsRuntime.Proc.send(call, {:timer, :attach, :attach_timeout})
    _ = :sys.get_state(call, :infinity)
    assert SystemsRuntime.Proc.alive?(call)
    refute_received {:voice_call, :end, _}
  end

  test "the call keeps no platform secrets in its state or status" do
    {call, _info, _model} = live_call()

    refute inspect(:sys.get_state(call, :infinity)) =~ "sk-test"
    refute inspect(:sys.get_status(call, :infinity)) =~ "sk-test"

    # Before the model starts, a crash report redacts the key.
    status = %{state: %{model_settings: %{"openai_api_key" => "sk-test"}}}
    refute inspect(SalixVoice.CallActor.format_status(status)) =~ "sk-test"
  end

  test "after a model transport loss the elapsed session time is the billing floor" do
    {call, info, model} = live_call()
    SystemsClock.sleep(20)

    # The last usage snapshot is older than the session.
    Fake.emit(model, {:closed, "connection_lost", %{"seconds" => 0}})
    await_end(call, :model_error)

    source_key = "voice:websocket:#{info.call_id}"
    settle_receive({:metered, %{source_key: ^source_key} = attrs})

    assert [%{component: :model_seconds, quantity: model_seconds}, _carrier] = attrs.components
    assert model_seconds >= 1
  end

  test "removing a caller number ends that number's phone call as revoked" do
    {call, info, model} =
      live_call(%{
        carrier: :twilio,
        carrier_call_id: "CA_removed",
        caller: %{"kind" => "e164", "value" => "+15557654321"},
        key_id: nil
      })

    assert :ok = SalixVoice.revoke_caller(info.group_id, "+15550000000")
    _ = :sys.get_state(call, :infinity)
    refute_received {:voice_call, :end, _}

    assert :ok = SalixVoice.revoke_caller(info.group_id, "+15557654321")
    settle_receive({:fake_model, ^model, {:append, :instructions, nil, _notice}})
    await_end(call, :revoked)
  end

  test "a model that fails before starting ends the call as a model error" do
    {:ok, %{call_id: call_id}} = admit()
    {:ok, call, _info} = SalixVoice.attach(call_id, SystemsRuntime.Proc.self())
    watch(call)
    settle_receive({:fake_model, model, {:started, _}})
    Fake.emit(model, {:error, %{"code" => "invalid_api_key"}})
    await_end(call, :model_error)
  end

  test "CallActor stays in :metering_pending and withholds :voice_drained until durable metering succeeds with the same source_key" do
    defmodule FailAllMetering do
      def authorize(_attrs), do: :ok
      def charge(_attrs), do: {:error, :db_unavailable}
    end

    defmodule FailRetryQueue do
      def enqueue(_attrs, _label), do: {:error, :oban_unavailable}
    end

    defmodule OkRetryQueue do
      def enqueue(attrs, label) do
        if pid = SystemsRuntime.get_env(:salix_voice, :test_pid) do
          SystemsRuntime.Proc.send(pid, {:durable_retry_enqueued, attrs, label})
        end

        {:ok, :queued}
      end
    end

    prev_retry = SystemsRuntime.fetch_env(:salix_voice, :metering_retry_mod)
    prev_retry_ms = SystemsRuntime.fetch_env(:salix_voice, :metering_retry_ms)

    SystemsRuntime.put_env(:salix_voice, :metering_mod, FailAllMetering)
    SystemsRuntime.put_env(:salix_voice, :metering_retry_mod, FailRetryQueue)
    SystemsRuntime.put_env(:salix_voice, :metering_retry_ms, 50)

    on_exit(fn ->
      case prev_retry do
        {:ok, val} -> SystemsRuntime.put_env(:salix_voice, :metering_retry_mod, val)
        :error -> SystemsRuntime.delete_env(:salix_voice, :metering_retry_mod)
      end

      case prev_retry_ms do
        {:ok, val} -> SystemsRuntime.put_env(:salix_voice, :metering_retry_ms, val)
        :error -> SystemsRuntime.delete_env(:salix_voice, :metering_retry_ms)
      end
    end)

    {call, info, model} = live_call()
    monitor = SystemsRuntime.Proc.monitor(call)
    drain_ref = SystemsRuntime.Proc.make_ref()

    SystemsRuntime.Proc.send(call, {:voice_drain, SystemsRuntime.Proc.self(), drain_ref})
    settle_receive({:fake_model, ^model, {:append, :instructions, nil, _notice}})
    SystemsRuntime.Proc.send(call, :voice_drain_now)
    settle_receive({:fake_model, ^model, :close})
    settle()

    # First metering attempt fails -> actor must stay alive in :metering_pending and NOT emit :voice_drained
    state = :sys.get_state(call, :infinity)
    assert state.phase == :metering_pending
    assert is_map(state.pending_metering_attrs)
    expected_source_key = "voice:websocket:#{info.call_id}"
    assert state.pending_metering_attrs.source_key == expected_source_key
    refute_received {:voice_drained, ^drain_ref, _}

    # Recover durable retry queue and trigger :retry_metering -> settles with same source_key, emits :voice_drained, stops :normal
    SystemsRuntime.put_env(:salix_voice, :metering_retry_mod, OkRetryQueue)
    SystemsRuntime.Proc.send(call, :retry_metering)

    settle_receive({:durable_retry_enqueued, queued_attrs, _label})
    assert queued_attrs.source_key == expected_source_key
    settle_receive({:voice_drained, ^drain_ref, call_id})
    assert call_id == info.call_id
    settle_receive({:DOWN, ^monitor, :process, ^call, :normal})
  end

  test "MeteringSpool recovers voice metering across Pod replacement via shared S3 object storage with exact source_key, owner, and admission snapshot without double settlement" do
    defmodule SpoolFailMetering do
      def authorize(_attrs),
        do: {:ok, %{authorized_at: ~U[2026-11-27 10:00:00.000000Z], binding_version: 11}}

      def charge(_attrs), do: {:error, :db_unavailable}
    end

    defmodule SpoolFailRetry do
      def enqueue(_attrs, _label), do: {:error, :oban_unavailable}
    end

    defmodule SpoolOkRetry do
      def enqueue(attrs, label) do
        if pid = SystemsRuntime.get_env(:salix_voice, :test_pid) do
          SystemsRuntime.Proc.send(pid, {:spool_replayed, attrs, label})
        end

        {:ok, :queued}
      end
    end

    defmodule BrokenSpoolBackend do
      @behaviour SalixVoice.MeteringSpool
      @impl true
      def put(_k, _v), do: {:error, :storage_down}
      @impl true
      def list, do: {:ok, []}
      @impl true
      def get(_k), do: {:error, :not_found}
      @impl true
      def delete(_k), do: :ok
    end

    spool_dir =
      Path.join(
        System.tmp_dir!(),
        "salix_voice_spool_test_#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    prev_retry = SystemsRuntime.fetch_env(:salix_voice, :metering_retry_mod)
    prev_dir = SystemsRuntime.fetch_env(:salix_voice, :metering_spool_dir)
    prev_backend = SystemsRuntime.fetch_env(:salix_voice, :metering_spool_backend)

    SystemsRuntime.put_env(:salix_voice, :metering_mod, SpoolFailMetering)
    SystemsRuntime.put_env(:salix_voice, :metering_retry_mod, SpoolFailRetry)
    SystemsRuntime.put_env(:salix_voice, :metering_spool_dir, spool_dir)

    SystemsRuntime.put_env(
      :salix_voice,
      :metering_spool_backend,
      SalixVoice.MeteringSpool.S3Backend
    )

    for key <- SalixVoice.MeteringSpool.list_entries(), do: SalixStore.S3.delete(key)

    on_exit(fn ->
      for key <- SalixVoice.MeteringSpool.list_entries(), do: SalixStore.S3.delete(key)

      case prev_retry do
        {:ok, val} -> SystemsRuntime.put_env(:salix_voice, :metering_retry_mod, val)
        :error -> SystemsRuntime.delete_env(:salix_voice, :metering_retry_mod)
      end

      case prev_dir do
        {:ok, val} -> SystemsRuntime.put_env(:salix_voice, :metering_spool_dir, val)
        :error -> SystemsRuntime.delete_env(:salix_voice, :metering_spool_dir)
      end

      case prev_backend do
        {:ok, val} -> SystemsRuntime.put_env(:salix_voice, :metering_spool_backend, val)
        :error -> SystemsRuntime.delete_env(:salix_voice, :metering_spool_backend)
      end

      File.rm_rf!(spool_dir)
    end)

    {call, info, model} = live_call()
    monitor = SystemsRuntime.Proc.monitor(call)
    expected_source_key = "voice:websocket:#{info.call_id}"

    SystemsRuntime.Proc.send(call, :voice_drain_now)
    settle_receive({:fake_model, ^model, :close})
    settle()

    # Verify actor entered :metering_pending and spooled to shared S3 storage, then terminate it
    assert :sys.get_state(call, :infinity).phase == :metering_pending
    assert [s3_key] = SalixVoice.MeteringSpool.list_entries()
    assert String.starts_with?(s3_key, "salix-voice/metering-spool/")

    SystemsRuntime.Proc.exit(call, :kill)
    settle_receive({:DOWN, ^monitor, :process, ^call, :killed})
    refute Process.alive?(call)

    # Wipe container local temp dir (simulating a brand new replacement Pod filesystem)
    File.rm_rf!(spool_dir)

    # Restore Oban retry queue and drain from an independent process via shared object storage
    SystemsRuntime.put_env(:salix_voice, :metering_retry_mod, SpoolOkRetry)
    assert :ok = SalixVoice.MeteringSpool.drain_once()

    assert_received {:spool_replayed, replayed, _label}
    assert replayed.source_key == expected_source_key
    assert replayed.authorized_at == ~U[2026-11-27 10:00:00.000000Z]
    assert replayed.binding_version == 11
    assert replayed.owner_snapshot["billing_account_id"] == "ba_voice"
    assert SalixVoice.MeteringSpool.list_entries() == []

    # Second drain_once produces zero duplicate settlements
    assert :ok = SalixVoice.MeteringSpool.drain_once()
    refute_received {:spool_replayed, _, _}

    # Verify persist/3 failure is NEVER silently swallowed by SalixVoice.charge/3
    SystemsRuntime.put_env(:salix_voice, :metering_retry_mod, SpoolFailRetry)
    SystemsRuntime.put_env(:salix_voice, :metering_spool_backend, BrokenSpoolBackend)

    assert {:error, {:spool_persist_failed, :oban_unavailable, :storage_down}} =
             SalixVoice.charge(
               info.group_id,
               %{
                 source_key: "voice:ws:broken_spool_1",
                 carrier: :ws,
                 components: [%{component: :model_seconds, meter_unit: :second, quantity: 5}]
               },
               "broken_spool_1"
             )
  end

  test "MeteringSpool.S3Backend paginates across next tokens, settles later pages despite page-1 delete failure, and propagates S3.list errors" do
    defmodule PaginatedSpoolS3 do
      def list(_prefix, opts) do
        case SystemsRuntime.get_env(:salix_voice, :test_s3_list_mode, :paginated) do
          :fail ->
            {:error, :s3_unavailable}

          :paginated ->
            case opts[:continuation_token] do
              nil ->
                {:ok,
                 %{
                   objects: [
                     %{
                       key: "salix-voice/metering-spool/page1.json",
                       etag: "e1",
                       size: 10,
                       last_modified: ""
                     }
                   ],
                   common_prefixes: [],
                   next: "tok_page_2"
                 }}

              "tok_page_2" ->
                {:ok,
                 %{
                   objects: [
                     %{
                       key: "salix-voice/metering-spool/page2.json",
                       etag: "e2",
                       size: 10,
                       last_modified: ""
                     }
                   ],
                   common_prefixes: [],
                   next: nil
                 }}
            end
        end
      end

      def get("salix-voice/metering-spool/page1.json", _opts) do
        {:ok,
         %{
           body:
             Jason.encode!(%{
               "group_id" => "grp_p1",
               "label" => "p1",
               "attrs" => %{
                 "source_key" => "voice:ws:page1_call",
                 "carrier" => "ws",
                 "owner_snapshot" => %{"billing_account_id" => "ba_p1"},
                 "components" => [
                   %{"component" => "model_seconds", "meter_unit" => "second", "quantity" => 5}
                 ]
               }
             }),
           etag: "e1",
           meta: %{}
         }}
      end

      def get("salix-voice/metering-spool/page2.json", _opts) do
        {:ok,
         %{
           body:
             Jason.encode!(%{
               "group_id" => "grp_p2",
               "label" => "p2",
               "attrs" => %{
                 "source_key" => "voice:ws:page2_call",
                 "carrier" => "ws",
                 "owner_snapshot" => %{"billing_account_id" => "ba_p2"},
                 "components" => [
                   %{"component" => "model_seconds", "meter_unit" => "second", "quantity" => 9}
                 ]
               }
             }),
           etag: "e2",
           meta: %{}
         }}
      end

      def delete("salix-voice/metering-spool/page1.json", _opts), do: {:error, :delete_denied}

      def delete("salix-voice/metering-spool/page2.json", _opts) do
        if pid = SystemsRuntime.get_env(:salix_voice, :test_pid) do
          SystemsRuntime.Proc.send(pid, {:spool_page_deleted, "page2"})
        end

        :ok
      end
    end

    defmodule PageSettleRetry do
      def enqueue(attrs, _label) do
        if pid = SystemsRuntime.get_env(:salix_voice, :test_pid) do
          SystemsRuntime.Proc.send(pid, {:spool_page_settled, attrs.source_key})
        end

        {:ok, :queued}
      end
    end

    prev_s3 = SystemsRuntime.fetch_env(:salix_store, :s3_backend)
    prev_backend = SystemsRuntime.fetch_env(:salix_voice, :metering_spool_backend)
    prev_retry = SystemsRuntime.fetch_env(:salix_voice, :metering_retry_mod)
    prev_mode = SystemsRuntime.fetch_env(:salix_voice, :test_s3_list_mode)

    parent = SystemsRuntime.Proc.self()
    handler = "spool-telemetry-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    SystemsRuntime.Telemetry.attach_many(
      handler,
      [
        [:salix_voice, :metering, :spool_list_failed],
        [:salix_voice, :metering, :spool_delete_failed]
      ],
      fn event, _measurements, _meta, _ ->
        SystemsRuntime.Proc.send(parent, {:spool_telemetry, event})
      end,
      nil
    )

    SystemsRuntime.put_env(:salix_store, :s3_backend, PaginatedSpoolS3)

    SystemsRuntime.put_env(
      :salix_voice,
      :metering_spool_backend,
      SalixVoice.MeteringSpool.S3Backend
    )

    SystemsRuntime.put_env(:salix_voice, :metering_retry_mod, PageSettleRetry)
    SystemsRuntime.put_env(:salix_voice, :test_s3_list_mode, :paginated)

    on_exit(fn ->
      SystemsRuntime.Telemetry.detach(handler)

      for {app, key, prev} <- [
            {:salix_store, :s3_backend, prev_s3},
            {:salix_voice, :metering_spool_backend, prev_backend},
            {:salix_voice, :metering_retry_mod, prev_retry},
            {:salix_voice, :test_s3_list_mode, prev_mode}
          ] do
        case prev do
          {:ok, val} -> SystemsRuntime.put_env(app, key, val)
          :error -> SystemsRuntime.delete_env(app, key)
        end
      end
    end)

    # 1. Page-1 delete failure MUST NOT block Page-2 settlement or deletion, and reports error + telemetry
    assert {:error,
            {:partial_drain,
             [{:delete_failed, "salix-voice/metering-spool/page1.json", :delete_denied}]}} =
             SalixVoice.MeteringSpool.drain_once()

    assert_received {:spool_page_settled, "voice:ws:page1_call"}
    assert_received {:spool_page_settled, "voice:ws:page2_call"}
    assert_received {:spool_page_deleted, "page2"}
    assert_received {:spool_telemetry, [:salix_voice, :metering, :spool_delete_failed]}

    # 2. S3.list error MUST propagate {:error, reason} (never :ok) and emit telemetry
    SystemsRuntime.put_env(:salix_voice, :test_s3_list_mode, :fail)
    assert {:error, :s3_unavailable} = SalixVoice.MeteringSpool.drain_once()
    assert_received {:spool_telemetry, [:salix_voice, :metering, :spool_list_failed]}
  end

  describe "visual CUA fast lane (call.mode and call.command)" do
    defp enable_router_persona do
      SystemsRuntime.put_env(:salix_voice, :test_preferences, %{
        "voice" => nil,
        "custom_voice" => nil,
        "router_calls" => true
      })

      SystemsRuntime.put_env(
        :salix_voice,
        :test_persona,
        {:ok,
         %{
           name: "Dot",
           agent_id: "agt_dot",
           tenant_id: "ten_1",
           persona: "",
           notes: "",
           sections: [],
           input: []
         }}
      )

      on_exit(fn ->
        SystemsRuntime.delete_env(:salix_voice, :test_preferences)
        SystemsRuntime.delete_env(:salix_voice, :test_persona)
      end)
    end

    test "call.mode updates mode, appends model instructions with nil delegation_id, dedupes, replays on resume, and ignores stale/non-ws" do
      enable_router_persona()
      {call, info, model} = live_call()
      socket = SystemsRuntime.Proc.self()

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_mode, %{mode: :cua, device_id: "dev_mac"}, socket}
      )

      settle_receive({:voice_call, :call_mode, :cua, "dev_mac"})
      settle_receive({:fake_model, ^model, {:append, :instructions, nil, mode_instr}})
      refute mode_instr =~ "dev_mac"

      # Duplicate mode + device_id is a no-op.
      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_mode, %{mode: :cua, device_id: "dev_mac"}, socket}
      )

      _ = :sys.get_state(call, :infinity)
      settle_refute_receive({:voice_call, :call_mode, :cua, "dev_mac"}, 30)

      # Explicit invalid device_id is rejected and does not overwrite or fallback.
      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_mode, %{mode: :cua, device_id: "bad id;rm"}, socket}
      )

      _ = :sys.get_state(call, :infinity)
      settle_refute_receive({:voice_call, :call_mode, :cua, _}, 30)

      # Stale socket cannot change mode.
      stale = SystemsRuntime.Proc.spawn(fn -> SystemsClock.sleep(:infinity) end)
      on_exit(fn -> SystemsRuntime.Proc.exit(stale, :kill) end)

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_mode, %{mode: :voice, device_id: nil}, stale}
      )

      _ = :sys.get_state(call, :infinity)
      settle_refute_receive({:voice_call, :call_mode, :voice, _}, 50)

      # Reconnect replays active CUA mode to the resumed socket.
      SystemsRuntime.Proc.send(call, {:voice_carrier, :disconnected, socket})
      _ = :sys.get_state(call, :infinity)

      assert {:ok, ^call, _} =
               SalixVoice.resume(info.resume_token, socket,
                 group_id: info.group_id,
                 key_id: "key_1",
                 audio_format: :pcmu_8k
               )

      settle_receive({:voice_call, :call_mode, :cua, "dev_mac"})

      # Switching back to voice clears device_id and appends mode instruction with nil delegation_id.
      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_mode, %{mode: :voice, device_id: nil}, socket}
      )

      settle_receive({:voice_call, :call_mode, :voice, nil})
      settle_receive({:fake_model, ^model, {:append, :instructions, nil, _}})

      # Resuming in voice mode also replays authoritative :voice mode.
      SystemsRuntime.Proc.send(call, {:voice_carrier, :disconnected, socket})
      _ = :sys.get_state(call, :infinity)

      assert {:ok, ^call, _} =
               SalixVoice.resume(info.resume_token, socket,
                 group_id: info.group_id,
                 key_id: "key_1",
                 audio_format: :pcmu_8k
               )

      settle_receive({:voice_call, :call_mode, :voice, nil})

      # Non-websocket (Twilio) carrier ignores call.mode and call.command.
      {twilio_call, _tinfo, _tmodel} =
        live_call(%{
          carrier: :twilio,
          carrier_call_id: "CA_cua_ignore",
          caller: %{"kind" => "e164", "value" => "+15551234567"},
          key_id: nil
        })

      SystemsRuntime.Proc.send(
        twilio_call,
        {:voice_carrier, :call_mode, %{mode: :cua, device_id: "dev_mac"}, socket}
      )

      SystemsRuntime.Proc.send(
        twilio_call,
        {:voice_carrier, :call_command, %{text: "open safari", device_id: "dev_mac"}, socket}
      )

      _ = :sys.get_state(twilio_call, :infinity)
      settle_refute_receive({:voice_call, :call_mode, :cua, _}, 50)
      settle_refute_receive({:ingress, _, _, %{"message_id" => "cmd_1"}, _, _}, 50)
    end

    test "call.mode before model start syncs on :started, and early call.command hangup still emits call_ended" do
      enable_router_persona()
      {call, _info, model} = live_call(%{}, start_model: false)
      socket = SystemsRuntime.Proc.self()

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_mode, %{mode: :cua, device_id: "dev_mac"}, socket}
      )

      settle_receive({:voice_call, :call_mode, :cua, "dev_mac"})
      settle_refute_receive({:fake_model, ^model, {:append, :instructions, _, _}}, 30)

      emit(model, call, {:started, "sess_cua_sync"})
      settle_receive({:fake_model, ^model, {:append, :commentary, nil, _greeting}})
      settle_receive({:fake_model, ^model, {:append, :instructions, nil, _cua_instr}})

      SystemsRuntime.Proc.send(call, {:voice_carrier, :hangup, :caller_hangup, socket})
      await_down(call)

      # Admitted call.command before greeting still sends voice.call_ended on hangup.
      {early_call, early_info, _early_model} = live_call(%{}, start_model: false)

      SystemsRuntime.Proc.send(
        early_call,
        {:voice_carrier, :call_command, %{text: "find budget.pdf", device_id: "dev_mac"}, socket}
      )

      early_group = early_info.group_id

      settle_receive(
        {:ingress, ^early_group, _,
         %{"event_type" => "voice.delegation", "message_id" => "cmd_1"}, _, _}
      )

      SystemsRuntime.Proc.send(early_call, {:voice_carrier, :hangup, :caller_hangup, socket})
      await_down(early_call)
      settle_receive({:ingress, ^early_group, _, %{"event_type" => "voice.call_ended"}, _, _})
    end

    test "early call.command after identity (before profile_done and model :started) holds voice.say until :started" do
      put_timer(:progress_thinking_ms, 20)
      enable_router_persona()

      SystemsRuntime.put_env(:salix_voice, :test_persona_identity, %{
        name: "Dot",
        agent_id: "agt_dot",
        tenant_id: "ten_1"
      })

      SystemsRuntime.put_env(:salix_voice, :test_persona_sleep_ms, 120)

      on_exit(fn ->
        SystemsRuntime.delete_env(:salix_voice, :test_persona_identity)
        SystemsRuntime.delete_env(:salix_voice, :test_persona_sleep_ms)
      end)

      {:ok, %{call_id: call_id}} = admit(%{})
      socket = SystemsRuntime.Proc.self()
      {:ok, call, info} = SalixVoice.attach(call_id, socket)
      watch(call)

      # Router identity may arrive right before or after attach.
      unless info.router_call, do: settle_receive({:voice_call, :identity, "Dot", true})

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_command, %{text: "open calendar", device_id: "dev_mac"}, socket}
      )

      group_id = info.group_id

      settle_receive(
        {:ingress, ^group_id, _, %{"event_type" => "voice.delegation", "message_id" => "cmd_1"},
         _, _}
      )

      # Thinking progress timer fires before model :started, and Router answers with voice.say.
      SystemsClock.sleep(30)

      assert {:ok, _} =
               provider(call, :say, info, %{
                 "text" => "Calendar opened.",
                 "delegation_id" => "cmd_1"
               })

      # Model starts after profile finishes, but has not emitted :started yet: zero appends sent.
      settle_receive({:fake_model, model, {:started, _opts}})
      settle_refute_receive({:fake_model, ^model, {:append, _, _, _}}, 30)

      # Once model reports :started, greeting and held voice.say are sent in order with nil delegation_id.
      emit(model, call, {:started, "sess_early_cmd"})
      settle_receive({:fake_model, ^model, {:append, :commentary, nil, _greeting}})
      settle_receive({:fake_model, ^model, {:append, :commentary, nil, "Calendar opened."}})
    end

    test "early voice.hang_up farewell is held until model :started and sent with nil delegation_id" do
      enable_router_persona()
      {call, info, model} = live_call(%{}, start_model: false)
      socket = SystemsRuntime.Proc.self()

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_command, %{text: "end now", device_id: "dev_mac"}, socket}
      )

      group_id = info.group_id

      settle_receive(
        {:ingress, ^group_id, _, %{"event_type" => "voice.delegation", "message_id" => "cmd_1"},
         _, _}
      )

      assert {:ok, %{"ending" => true}} =
               provider(call, :hang_up, info, %{
                 "text" => "See you soon.",
                 "delegation_id" => "cmd_1"
               })

      # Before model :started, no append is sent.
      settle_refute_receive({:fake_model, ^model, {:append, _, _, _}}, 30)

      # On model :started, held farewell is flushed with delegation_id: nil.
      emit(model, call, {:started, "sess_early_hangup"})
      settle_receive({:fake_model, ^model, {:append, :commentary, nil, "See you soon."}})
    end

    test "inflight local command cap counts :task delegations, releases on :done, and rate limit persists across resume" do
      enable_router_persona()
      {call, info, _model} = live_call()
      socket = SystemsRuntime.Proc.self()

      # 8 commands handed off to :task still occupy all 8 inflight slots.
      for idx <- 1..8 do
        SystemsRuntime.Proc.send(
          call,
          {:voice_carrier, :call_command, %{text: "task #{idx}", device_id: "dev_mac"}, socket}
        )

        id = "cmd_#{idx}"
        settle_receive({:voice_call, :delegation, %{delegation_id: ^id, status: "started"}})

        assert {:ok, _} =
                 provider(call, :say, info, %{
                   "text" => "Started #{idx}",
                   "delegation_id" => id,
                   "task_id" => "tsk_#{idx}",
                   "task_title" => "Task #{idx}"
                 })
      end

      # 9th command is rejected while all 8 are in :task.
      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_command, %{text: "task 9", device_id: "dev_mac"}, socket}
      )

      _ = :sys.get_state(call, :infinity)
      settle_refute_receive({:voice_call, :delegation, %{delegation_id: "cmd_9", status: _}}, 30)

      # Finishing task 1 frees one inflight slot so cmd_9 succeeds.
      assert {:ok, _} =
               provider(call, :say, info, %{"text" => "Finished 1", "task_id" => "tsk_1"})

      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_1", status: "done"}})

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_command, %{text: "task 9", device_id: "dev_mac"}, socket}
      )

      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_9", status: "started"}})

      # Finish task 2 and disconnect/resume: rate limit (10 per 10s) persists across resume.
      assert {:ok, _} =
               provider(call, :say, info, %{"text" => "Finished 2", "task_id" => "tsk_2"})

      SystemsRuntime.Proc.send(call, {:voice_carrier, :disconnected, socket})
      _ = :sys.get_state(call, :infinity)

      assert {:ok, ^call, _} =
               SalixVoice.resume(info.resume_token, socket,
                 group_id: info.group_id,
                 key_id: "key_1",
                 audio_format: :pcmu_8k
               )

      # 10th command within window succeeds, 11th is rate-limited even with a free inflight slot.
      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_command, %{text: "task 10", device_id: "dev_mac"}, socket}
      )

      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_10", status: "started"}})

      assert {:ok, _} =
               provider(call, :say, info, %{"text" => "Finished 3", "task_id" => "tsk_3"})

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_command, %{text: "task 11", device_id: "dev_mac"}, socket}
      )

      _ = :sys.get_state(call, :infinity)
      settle_refute_receive({:voice_call, :delegation, %{delegation_id: "cmd_11", status: _}}, 30)
    end

    test "a text-only call runs Router commands with no voice model, speech, Home ending or metered time" do
      enable_router_persona()

      # Even with Router phone calls turned off for the Group, the desktop channel is the Router's.
      SystemsRuntime.put_env(:salix_voice, :test_preferences, %{
        "voice" => nil,
        "custom_voice" => nil,
        "router_calls" => false
      })

      {:ok, %{call_id: call_id}} = admit(%{audio_format: :pcm16_24k, text_only?: true})
      {:ok, call, info} = SalixVoice.attach(call_id, SystemsRuntime.Proc.self())
      watch(call)
      socket = SystemsRuntime.Proc.self()
      assert info.text_only? == true
      assert settle_until(fn -> :sys.get_state(call, :infinity).router_call? end)

      # Compatibility silence from an older client goes nowhere.
      SystemsRuntime.Proc.send(call, {:voice_carrier, :audio, :binary.copy(<<0>>, 960)})

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_command, %{text: "open mail", device_id: "dev_mac"}, socket}
      )

      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_1", status: "started"}})

      settle_receive(
        {:ingress, _, content, %{"event_type" => "voice.delegation"} = metadata, _, _}
      )

      assert metadata["voice_text_only"] == true
      assert content =~ "open mail"

      # The Router cannot hang the person's channel up; it stays open.
      assert {:error, {:bad_request, _}} = provider(call, :hang_up, info, %{})
      assert :sys.get_state(call, :infinity).phase == :live

      assert {:ok, _} =
               provider(call, :say, info, %{"text" => "Mail is open.", "delegation_id" => "cmd_1"})

      settle_receive(
        {:voice_call, :delegation,
         %{delegation_id: "cmd_1", status: "done", summary: "Mail is open."}}
      )

      # Minutes attached still meter no model or carrier time.
      state = :sys.get_state(call, :infinity)
      later = state.started_mono + System.convert_time_unit(300, :second, :native)

      assert [
               %{component: :model_seconds, quantity: 0},
               %{component: :carrier_seconds, quantity: 0}
             ] = SalixVoice.CallActor.metering_attrs(%{state | ended_mono: later}).components

      SystemsRuntime.Proc.send(call, {:voice_carrier, :hangup, :caller_hangup, socket})
      await_end(call, :caller_hangup)

      refute_received {:archive_call, _, _, _, _, _}

      # Nothing to charge.
      refute_received {:metered, _}
      refute_received {:fake_model, _, {:started, _}}
      settle_refute_receive({:ingress, _, _, %{"event_type" => "voice.call_ended"}, _, _}, 50)
    end

    test "a text-only call needs neither the voice model key nor voice-seconds admission" do
      enable_router_persona()
      {:ok, _} = Settings.update(%{"clear_secrets" => ["openai_api_key"]})

      SystemsRuntime.put_env(
        :salix_voice,
        :test_admission,
        {:error,
         {:billing_unavailable,
          struct!(BillingCore.FeeControl.Decision,
            allowed?: false,
            reason: "insufficient_credits"
          )}}
      )

      on_exit(fn -> SystemsRuntime.put_env(:salix_voice, :test_admission, :ok) end)

      assert {:error, :not_configured} = admit(%{})
      assert {:ok, %{call_id: call_id}} = admit(%{text_only?: true})
      call = SalixVoice.whereis(call_id)
      assert SystemsRuntime.Proc.is_process(call)
      assert settle_until(fn -> :sys.get_state(call, :infinity).router_call? end)
      settle_refute_receive({:fake_model, _, {:started, _}}, 20)
    end

    test "the Router's implicit word for a pruned command reaches no delegation of its Task" do
      enable_router_persona()
      {call, info, _model} = live_call()
      socket = SystemsRuntime.Proc.self()

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_command, %{text: "task 1", device_id: "dev_mac"}, socket}
      )

      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_1", status: "started"}})

      assert {:ok, _} =
               provider(call, :say, info, %{
                 "text" => "Started",
                 "delegation_id" => "cmd_1",
                 "task_id" => "tsk_T"
               })

      # cmd_1 was answered and then pruned from the call's delegations.
      :sys.replace_state(call, fn state ->
        %{state | delegations: Map.delete(state.delegations, "cmd_1")}
      end)

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_command, %{text: "task 2", device_id: "dev_mac"}, socket}
      )

      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_2", status: "started"}})

      assert {:ok, _} =
               provider(call, :say, info, %{
                 "text" => "B started",
                 "delegation_id" => "cmd_2",
                 "task_id" => "tsk_T"
               })

      assert {:ok, _} =
               provider(call, :say, info, %{
                 "text" => "A late",
                 "delegation_id" => "cmd_1",
                 "delegation_implicit" => true,
                 "task_id" => "tsk_T"
               })

      assert :sys.get_state(call, :infinity).delegations["cmd_2"].status == :task

      # Named explicitly, an unknown id is still refused.
      assert {:error, {:bad_request, "unknown delegation_id"}} =
               provider(call, :say, info, %{"text" => "A late", "delegation_id" => "cmd_1"})
    end

    test "call.task_cancelled frees the inflight places of the cancelled commands, also before a Task is confirmed" do
      enable_router_persona()
      {call, info, _model} = live_call()
      socket = SystemsRuntime.Proc.self()
      stale = SystemsRuntime.Proc.spawn(fn -> SystemsClock.sleep(:infinity) end)
      on_exit(fn -> SystemsRuntime.Proc.exit(stale, :kill) end)

      inflight = fn ->
        call
        |> :sys.get_state(:infinity)
        |> Map.fetch!(:delegations)
        |> Enum.count(fn {_id, d} -> d[:local?] == true and d.status in [:pending, :task] end)
      end

      cancel = fn id, task_id, from ->
        SystemsRuntime.Proc.send(
          call,
          {:voice_carrier, :task_cancelled, %{delegation_id: id, task_id: task_id}, from}
        )
      end

      for idx <- 1..8 do
        SystemsRuntime.Proc.send(
          call,
          {:voice_carrier, :call_command, %{text: "task #{idx}", device_id: "dev_mac"}, socket}
        )

        id = "cmd_#{idx}"
        settle_receive({:voice_call, :delegation, %{delegation_id: ^id, status: "started"}})

        # Only noted with its Task: the command is still pending.
        assert {:ok, _} =
                 provider(call, :note, info, %{
                   "text" => "Working #{idx}",
                   "delegation_id" => id,
                   "task_id" => "tsk_#{idx}"
                 })
      end

      assert inflight.() == 8

      # A stale socket's cancel, another Task's, or an unknown command's ends nothing.
      cancel.("cmd_1", "tsk_1", stale)
      cancel.("cmd_1", "tsk_2", socket)
      cancel.("cmd_404", "tsk_1", socket)
      assert inflight.() == 8
      settle_refute_receive({:voice_call, :delegation, %{status: "done"}}, 30)

      for idx <- 1..8 do
        id = "cmd_#{idx}"
        cancel.(id, "tsk_#{idx}", socket)

        settle_receive(
          {:voice_call, :delegation, %{delegation_id: ^id, status: "done", summary: nil}}
        )

        # The Router's late word for it changes nothing.
        assert {:ok, _} =
                 provider(call, :say, info, %{
                   "text" => "Stopped #{idx}",
                   "delegation_id" => id,
                   "task_id" => "tsk_#{idx}"
                 })
      end

      assert inflight.() == 0
      settle_refute_receive({:voice_call, :delegation, %{status: "done"}}, 30)

      # Again for the same command: nothing more.
      cancel.("cmd_1", "tsk_1", socket)
      _ = :sys.get_state(call, :infinity)

      settle_refute_receive(
        {:voice_call, :delegation, %{delegation_id: "cmd_1", status: "done"}},
        30
      )

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_command, %{text: "task 9", device_id: "dev_mac"}, socket}
      )

      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_9", status: "started"}})
      assert inflight.() == 1
    end

    test "call.task_cancelled ends only the named command, never another of the same Task nor the Router's own" do
      enable_router_persona()
      {call, info, model} = live_call()
      socket = SystemsRuntime.Proc.self()

      status = fn id -> :sys.get_state(call, :infinity).delegations[id].status end

      for idx <- 1..2 do
        SystemsRuntime.Proc.send(
          call,
          {:voice_carrier, :call_command, %{text: "task #{idx}", device_id: "dev_mac"}, socket}
        )

        id = "cmd_#{idx}"
        settle_receive({:voice_call, :delegation, %{delegation_id: ^id, status: "started"}})

        assert {:ok, _} =
                 provider(call, :say, info, %{
                   "text" => "Started",
                   "delegation_id" => id,
                   "task_id" => "tsk_shared"
                 })
      end

      emit(model, call, {:delegation, "dlg_1", 500})
      settle_receive({:voice_call, :delegation, %{delegation_id: "dlg_1", status: "started"}})

      assert {:ok, _} =
               provider(call, :note, info, %{
                 "text" => "Looking",
                 "delegation_id" => "dlg_1",
                 "task_id" => "tsk_shared"
               })

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :task_cancelled, %{delegation_id: "dlg_1", task_id: "tsk_shared"},
         socket}
      )

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :task_cancelled, %{delegation_id: "cmd_1", task_id: "tsk_shared"},
         socket}
      )

      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_1", status: "done"}})
      assert status.("cmd_1") == :done
      assert status.("cmd_2") == :task
      assert status.("dlg_1") == :pending

      settle_refute_receive(
        {:voice_call, :delegation, %{delegation_id: "cmd_2", status: "done"}},
        30
      )

      settle_refute_receive(
        {:voice_call, :delegation, %{delegation_id: "dlg_1", status: "done"}},
        30
      )
    end

    test "a cancelled command's late Router words reach no other delegation of its Task" do
      enable_router_persona()
      {call, info, model} = live_call()
      socket = SystemsRuntime.Proc.self()

      status = fn id -> :sys.get_state(call, :infinity).delegations[id].status end

      command = fn idx ->
        SystemsRuntime.Proc.send(
          call,
          {:voice_carrier, :call_command, %{text: "task #{idx}", device_id: "dev_mac"}, socket}
        )

        id = "cmd_#{idx}"
        settle_receive({:voice_call, :delegation, %{delegation_id: ^id, status: "started"}})
      end

      # A only noted on Task T, then cancelled by the client.
      command.(1)

      assert {:ok, _} =
               provider(call, :note, info, %{
                 "text" => "A working",
                 "delegation_id" => "cmd_1",
                 "task_id" => "tsk_T"
               })

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :task_cancelled, %{delegation_id: "cmd_1", task_id: "tsk_T"}, socket}
      )

      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_1", status: "done"}})

      # B and the Router's own delegation are handed to the same Task.
      command.(2)

      assert {:ok, _} =
               provider(call, :say, info, %{
                 "text" => "B started",
                 "delegation_id" => "cmd_2",
                 "task_id" => "tsk_T"
               })

      emit(model, call, {:delegation, "dlg_1", 500})
      settle_receive({:voice_call, :delegation, %{delegation_id: "dlg_1", status: "started"}})

      assert {:ok, _} =
               provider(call, :say, info, %{
                 "text" => "Router started",
                 "delegation_id" => "dlg_1",
                 "task_id" => "tsk_T"
               })

      assert status.("cmd_2") == :task
      assert status.("dlg_1") == :task

      # A's late words, named or implicit, reach neither.
      for op <- [:say, :note], implicit? <- [false, true] do
        assert {:ok, _} =
                 provider(call, op, info, %{
                   "text" => "A late",
                   "delegation_id" => "cmd_1",
                   "delegation_implicit" => implicit?,
                   "task_id" => "tsk_T"
                 })
      end

      assert status.("cmd_2") == :task
      assert status.("dlg_1") == :task
      settle_refute_receive({:voice_call, :delegation, %{summary: "A late"}}, 30)

      settle_refute_receive(
        {:voice_call, :delegation, %{status: "done", delegation_id: "cmd_2"}},
        30
      )

      # The Task's own result, naming no delegation, still ends both.
      assert {:ok, _} = provider(call, :say, info, %{"text" => "T done", "task_id" => "tsk_T"})

      settle_receive(
        {:voice_call, :delegation, %{delegation_id: "cmd_2", status: "done", summary: "T done"}}
      )

      settle_receive(
        {:voice_call, :delegation, %{delegation_id: "dlg_1", status: "done", summary: "T done"}}
      )
    end

    test "completing an older long local task after 32 short commands emits done and replays on resume" do
      enable_router_persona()
      {call, info, _model} = live_call()
      socket = SystemsRuntime.Proc.self()

      # Start 1 old long Task (cmd_1).
      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_command, %{text: "long job", device_id: "dev_mac"}, socket}
      )

      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_1", status: "started"}})

      assert {:ok, _} =
               provider(call, :say, info, %{
                 "text" => "Running long job",
                 "delegation_id" => "cmd_1",
                 "task_id" => "tsk_long",
                 "task_title" => "Long job"
               })

      # Complete 32 short commands across rate-limit windows.
      for idx <- 2..33 do
        if rem(idx - 2, 8) == 0, do: SystemsClock.sleep(10_001)

        SystemsRuntime.Proc.send(
          call,
          {:voice_carrier, :call_command, %{text: "short #{idx}", device_id: "dev_mac"}, socket}
        )

        id = "cmd_#{idx}"
        settle_receive({:voice_call, :delegation, %{delegation_id: ^id, status: "started"}})

        assert {:ok, _} =
                 provider(call, :say, info, %{"text" => "Short done", "delegation_id" => id})

        settle_receive({:voice_call, :delegation, %{delegation_id: ^id, status: "done"}})
      end

      # Now finish the old long Task: its "done" update must be emitted and retained for resume.
      assert {:ok, _} =
               provider(call, :say, info, %{"text" => "Long job done", "task_id" => "tsk_long"})

      settle_receive(
        {:voice_call, :delegation,
         %{delegation_id: "cmd_1", status: "done", summary: "Long job done"}}
      )

      SystemsRuntime.Proc.send(call, {:voice_carrier, :disconnected, socket})
      _ = :sys.get_state(call, :infinity)

      assert {:ok, ^call, _} =
               SalixVoice.resume(info.resume_token, socket,
                 group_id: info.group_id,
                 key_id: "key_1",
                 audio_format: :pcmu_8k
               )

      settle_receive(
        {:voice_call, :delegation,
         %{delegation_id: "cmd_1", status: "done", summary: "Long job done"}}
      )
    end

    test "call.command uses nil model delegation_id, snapshots mode, caps inflight, and keeps CUA progress quiet" do
      put_timer(:progress_thinking_ms, 30)
      put_timer(:progress_apology_ms, 60)

      # Ignored when router_call? is false.
      {non_router, _nr_info, _nr_model} = live_call()
      socket = SystemsRuntime.Proc.self()

      SystemsRuntime.Proc.send(
        non_router,
        {:voice_carrier, :call_command, %{text: "open notes", device_id: "dev_mac"}, socket}
      )

      _ = :sys.get_state(non_router, :infinity)
      settle_refute_receive({:ingress, _, _, %{"message_id" => "cmd_1"}, _, _}, 50)
      SystemsRuntime.Proc.send(non_router, {:voice_carrier, :hangup, :caller_hangup, socket})
      await_down(non_router)

      enable_router_persona()
      {call, info, model} = live_call()
      expected_group_id = info.group_id

      # Snapshot: real model delegation created in CUA mode keeps its snapshot even after mode flips.
      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_mode, %{mode: :cua, device_id: "dev_snap"}, socket}
      )

      settle_receive({:voice_call, :call_mode, :cua, "dev_snap"})
      emit(model, call, {:delegation, "dlg_real", 100})

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_mode, %{mode: :voice, device_id: nil}, socket}
      )

      settle_receive(
        {:ingress, ^expected_group_id, _,
         %{"event_type" => "voice.delegation", "message_id" => "dlg_real"} = real_meta, _, _}
      )

      assert real_meta["voice_cua_mode"] == true
      assert real_meta["voice_cua_device_id"] == "dev_snap"

      assert {:ok, _} =
               provider(call, :say, info, %{"text" => "Real done.", "delegation_id" => "dlg_real"})

      settle_receive({:fake_model, ^model, {:append, :commentary, "dlg_real", "Real done."}})

      # Invalid explicit device_id on call.command is rejected without falling back.
      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_command, %{text: "bad dev", device_id: "bad id"}, socket}
      )

      _ = :sys.get_state(call, :infinity)

      settle_refute_receive(
        {:ingress, ^expected_group_id, _, %{"message_id" => "cmd_1"}, _, _},
        30
      )

      # Valid call.command bypasses model delegation and sends nil delegation_id on model append.
      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_command, %{text: "open safari on mac", device_id: "dev_mac"},
         socket}
      )

      settle_receive(
        {:voice_call, :delegation,
         %{delegation_id: "cmd_1", status: "started", summary: "open safari on mac"}}
      )

      settle_receive({:voice_call, :state, :working})

      settle_receive(
        {:ingress, ^expected_group_id, _content,
         %{"event_type" => "voice.delegation", "message_id" => "cmd_1"} = metadata, source_id,
         opts}
      )

      assert source_id == "im_provider:voice:conn_voice:#{info.call_id}:cmd_1"
      assert opts[:trusted_source_text] == "open safari on mac"
      assert metadata["message_id"] == "cmd_1"
      assert metadata["voice_cua_mode"] == true
      assert metadata["voice_cua_device_id"] == "dev_mac"
      assert metadata["voice_carrier"] == "websocket"
      assert metadata["api_key_principal"] == "api_key|key_1|comma_user|usr_creator"

      # CUA progress timers skip the spoken apology, and never repeat the command's own words as progress.
      SystemsClock.sleep(80)
      _ = :sys.get_state(call, :infinity)

      settle_receive(
        {:voice_call, :delegation, %{delegation_id: "cmd_1", status: "progress", summary: nil}}
      )

      settle_refute_receive({:fake_model, ^model, {:append, :commentary, _, _}}, 30)

      assert {:ok, _} =
               provider(call, :say, info, %{"text" => "Done.", "delegation_id" => "cmd_1"})

      settle_receive({:fake_model, ^model, {:append, :commentary, nil, "Done."}})
      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_1", status: "done"}})

      # In-flight local command cap (8) rejects the 9th concurrent command.
      for idx <- 1..9 do
        SystemsRuntime.Proc.send(
          call,
          {:voice_carrier, :call_command, %{text: "cmd #{idx}", device_id: "dev_mac"}, socket}
        )
      end

      _ = :sys.get_state(call, :infinity)
      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_9", status: "started"}})
      settle_refute_receive({:voice_call, :delegation, %{delegation_id: "cmd_10", status: _}}, 40)
    end

    defmodule DirectQccIngress do
      @moduledoc false
      def set_owner(pid), do: SystemsRuntime.PersistentTerm.put({__MODULE__, :owner}, pid)
      def set_mode(mode), do: SystemsRuntime.PersistentTerm.put({__MODULE__, :mode}, mode)

      def reset do
        SystemsRuntime.PersistentTerm.erase({__MODULE__, :owner})
        SystemsRuntime.PersistentTerm.erase({__MODULE__, :mode})
      end

      def dispatch_quick_cua_task(group_id, router_agent_id, attrs) do
        owner = SystemsRuntime.PersistentTerm.get({__MODULE__, :owner})
        send(owner, {:direct_qcc_dispatch, group_id, router_agent_id, attrs})

        case SystemsRuntime.PersistentTerm.get({__MODULE__, :mode}, :ok) do
          mode when mode in [:ok, :task_closed, :not_found, :forbidden] ->
            {:ok, %{"task_id" => "conv_direct_1", "task_title" => "Check Slack"}}

          {:hold, gate_pid} ->
            ref = make_ref()
            send(gate_pid, {:dispatch_held, self(), ref})

            receive do
              {:release, ^ref, reply} -> reply
            end

          :fallback ->
            {:fallback, :placement_unavailable}

          :error ->
            {:error, :indeterminate_timeout}
        end
      end

      def append_quick_cua_turn(_group_id, task_id, _router, attrs) do
        send(
          SystemsRuntime.PersistentTerm.get({__MODULE__, :owner}),
          {:direct_qcc_append, task_id, attrs}
        )

        case SystemsRuntime.PersistentTerm.get({__MODULE__, :mode}, :ok) do
          reason when reason in [:task_closed, :not_found, :forbidden] -> {:error, reason}
          _ -> {:ok, %{}}
        end
      end

      def close_quick_cua_task(group_id, task_id) do
        owner = SystemsRuntime.PersistentTerm.get({__MODULE__, :owner})
        send(owner, {:direct_qcc_cancel, group_id, task_id})
        :ok
      end

      def enqueue_group_router_im_provider_message(group_id, content, metadata, source_id, opts) do
        owner = SystemsRuntime.PersistentTerm.get({__MODULE__, :owner})
        send(owner, {:router_fallback_ingress, group_id, content, metadata, source_id, opts})
        {:ok, %{}}
      end
    end

    defp enable_direct_qcc do
      enable_router_persona()
      prev_ingress = SystemsRuntime.fetch_env(:salix_voice, :ingress_mod)
      DirectQccIngress.set_owner(SystemsRuntime.Proc.self())
      DirectQccIngress.set_mode(:ok)
      SystemsRuntime.put_env(:salix_voice, :ingress_mod, DirectQccIngress)

      on_exit(fn ->
        DirectQccIngress.reset()

        case prev_ingress do
          {:ok, mod} -> SystemsRuntime.put_env(:salix_voice, :ingress_mod, mod)
          :error -> SystemsRuntime.delete_env(:salix_voice, :ingress_mod)
        end
      end)
    end

    test "commands during creation share one Task, supersede in order, and rotate after closure" do
      enable_direct_qcc()
      socket = self()
      DirectQccIngress.set_mode({:hold, socket})
      {:ok, %{call_id: id}} = admit(%{text_only?: true})
      {:ok, call, info} = SalixVoice.attach(id, socket)
      assert settle_until(fn -> :sys.get_state(call, :infinity).router_call? end)

      command = fn text, device ->
        send(call, {:voice_carrier, :call_command, %{text: text, device_id: device}, socket})
      end

      command.("Open", "mac")
      settle_receive({:dispatch_held, creator, gate})
      command.("Calendar", "mac")
      command.("Show tomorrow", "mac")
      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_3", status: "started"}})
      send(creator, {:release, gate, {:ok, %{"task_id" => "t1"}}})
      settle_receive({:direct_qcc_append, "t1", %{"text" => "Calendar", "turn_seq" => 2}})
      settle_receive({:direct_qcc_append, "t1", %{"text" => "Show tomorrow", "turn_seq" => 3}})

      settle_receive(
        {:voice_call, :delegation, %{delegation_id: "cmd_3", task_id: "t1", status: "progress"}}
      )

      for op <- [:note, :complete, :fail, :cancelled] do
        assert {:ok, %{"delivered" => false}} =
                 provider(call, op, info, %{
                   "delegation_id" => "cmd_2",
                   "turn_seq" => 2,
                   "task_id" => "t1",
                   "text" => "stale"
                 })
      end

      DirectQccIngress.set_mode(:task_closed)
      command.("Next week", "mac")
      settle_receive({:direct_qcc_append, "t1", %{"delegation_id" => "cmd_4"}})
      settle_receive({:direct_qcc_dispatch, _, _, %{"delegation_id" => "cmd_4", "turn_seq" => 1}})

      settle_receive(
        {:voice_call, :delegation,
         %{delegation_id: "cmd_4", task_id: "conv_direct_1", status: "progress"}}
      )

      command.("Open", "second")
      settle_receive({:direct_qcc_cancel, _, "conv_direct_1"})
      settle_receive({:direct_qcc_dispatch, _, _, %{"device_id" => "second", "turn_seq" => 1}})
    end

    test "a missing or forbidden binding cannot strand later commands" do
      enable_direct_qcc()
      socket = self()
      {:ok, %{call_id: id}} = admit(%{text_only?: true})
      {:ok, call, _} = SalixVoice.attach(id, socket)
      assert settle_until(fn -> :sys.get_state(call, :infinity).router_call? end)

      command = fn text ->
        send(call, {:voice_carrier, :call_command, %{text: text, device_id: "mac"}, socket})
      end

      command.("Open Calendar")

      settle_receive(
        {:voice_call, :delegation,
         %{delegation_id: "cmd_1", status: "progress", task_id: "conv_direct_1"}}
      )

      DirectQccIngress.set_mode(:not_found)
      command.("Tomorrow")
      settle_receive({:direct_qcc_dispatch, _, _, %{"delegation_id" => "cmd_2", "turn_seq" => 1}})

      settle_receive(
        {:voice_call, :delegation,
         %{delegation_id: "cmd_2", status: "progress", task_id: "conv_direct_1"}}
      )

      DirectQccIngress.set_mode(:forbidden)
      command.("Previous week")
      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_3", status: "failed"}})
      command.("Next week")
      settle_receive({:direct_qcc_dispatch, _, _, %{"delegation_id" => "cmd_4", "turn_seq" => 1}})
    end

    test "eight commands fill the slots during creation and hangup closes the bound Task" do
      enable_direct_qcc()
      socket = self()
      DirectQccIngress.set_mode({:hold, socket})
      {:ok, %{call_id: id}} = admit(%{text_only?: true})
      {:ok, call, info} = SalixVoice.attach(id, socket)
      watch(call)
      assert settle_until(fn -> :sys.get_state(call, :infinity).router_call? end)

      command = fn text ->
        send(call, {:voice_carrier, :call_command, %{text: text, device_id: "mac"}, socket})
      end

      for n <- 1..8, do: command.("Request #{n}")
      settle_receive({:dispatch_held, creator, gate})
      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_8", status: "started"}})
      command.("Blocked at capacity")
      assert :sys.get_state(call, :infinity).cua_cmd_seq == 8

      send(creator, {:release, gate, {:ok, %{"task_id" => "t1"}}})

      settle_receive(
        {:voice_call, :delegation, %{delegation_id: "cmd_8", status: "progress", task_id: "t1"}}
      )

      refute_received {:voice_call, :delegation,
                       %{delegation_id: "cmd_1", status: "progress", task_id: "t1"}}

      assert {:ok, %{"delivered" => false}} =
               provider(call, :cancelled, info, %{
                 "delegation_id" => "cmd_1",
                 "turn_seq" => 1,
                 "task_id" => "t1"
               })

      assert :sys.get_state(call, :infinity).delegations["cmd_8"].status == :task

      command.("Admitted after supersession")

      settle_receive(
        {:direct_qcc_append, "t1",
         %{"delegation_id" => "cmd_9", "text" => "Admitted after supersession"}}
      )

      settle_receive(
        {:voice_call, :delegation, %{delegation_id: "cmd_9", status: "progress", task_id: "t1"}}
      )

      send(call, {:voice_carrier, :hangup, :caller_hangup, socket})
      settle_receive({:voice_call, :end, :caller_hangup})
      settle_receive({:direct_qcc_cancel, _, "t1"})
      refute_received {:voice_call, :delegation, %{delegation_id: "cmd_9", status: "done"}}
    end

    test "a refused create sends waiting commands to the Router in call order" do
      enable_direct_qcc()
      socket = self()
      DirectQccIngress.set_mode({:hold, socket})
      {:ok, %{call_id: id}} = admit(%{text_only?: true})
      {:ok, call, _} = SalixVoice.attach(id, socket)
      assert settle_until(fn -> :sys.get_state(call, :infinity).router_call? end)

      for text <- ["Open Calendar", "Tomorrow", "Morning"] do
        send(call, {:voice_carrier, :call_command, %{text: text, device_id: "mac"}, socket})
      end

      settle_receive({:dispatch_held, creator, gate})
      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_3", status: "started"}})
      send(creator, {:release, gate, {:fallback, :explicit_model_required}})

      ids =
        for _ <- 1..3 do
          settle_receive({:router_fallback_ingress, _, _, %{"message_id" => command_id}, _, _})
          command_id
        end

      assert ids == ["cmd_1", "cmd_2", "cmd_3"]
    end

    test "an indeterminate create settles all commands waiting on it" do
      enable_direct_qcc()
      socket = self()
      DirectQccIngress.set_mode({:hold, socket})
      {:ok, %{call_id: id}} = admit(%{text_only?: true})
      {:ok, call, _} = SalixVoice.attach(id, socket)
      assert settle_until(fn -> :sys.get_state(call, :infinity).router_call? end)

      for text <- ["Open", "Calendar"] do
        send(call, {:voice_carrier, :call_command, %{text: text, device_id: "mac"}, socket})
      end

      settle_receive({:dispatch_held, creator, gate})
      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_2", status: "started"}})
      send(creator, {:release, gate, {:error, :indeterminate_timeout}})

      for id <- ["cmd_1", "cmd_2"] do
        settle_receive({:voice_call, :delegation, %{delegation_id: ^id, status: "failed"}})
      end

      settle_refute_receive({:router_fallback_ingress, _, _, _, _, _}, 30)
    end

    test "text-only QCC call dispatches directly to Worker Task, handles :fail, cancels orphans on in-flight cancel, and falls back on error" do
      enable_direct_qcc()

      {:ok, %{call_id: call_id}} = admit(%{audio_format: :pcm16_24k, text_only?: true})
      {:ok, call, info} = SalixVoice.attach(call_id, SystemsRuntime.Proc.self())
      watch(call)
      socket = SystemsRuntime.Proc.self()
      assert settle_until(fn -> :sys.get_state(call, :infinity).router_call? end)

      # 1. Direct single-hop dispatch: hands off to :task with task_id/task_title and zero Router ingress.
      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_command,
         %{
           text: "Reply to Bob",
           device_id: "dev_mac",
           client_request_id: "req-qcc-1",
           active_app: "Slack"
         }, socket}
      )

      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_1", status: "started"}})

      settle_receive(
        {:direct_qcc_dispatch, _, _,
         %{
           "device_id" => "dev_mac",
           "delegation_id" => "cmd_1",
           "text" => "Reply to Bob",
           "active_app" => "Slack"
         }}
      )

      settle_receive(
        {:voice_call, :delegation,
         %{
           delegation_id: "cmd_1",
           status: "progress",
           task_id: "conv_direct_1",
           task_title: "Check Slack",
           client_request_id: "req-qcc-1"
         }}
      )

      settle_refute_receive({:router_fallback_ingress, _, _, _, _, _}, 30)

      # 2. Duplicate :note text is deduplicated; :fail ends the :task delegation as "failed".
      assert {:ok, _} =
               provider(call, :note, info, %{
                 "text" => "Opening Slack…",
                 "delegation_id" => "cmd_1",
                 "task_id" => "conv_direct_1"
               })

      settle_receive(
        {:voice_call, :delegation,
         %{delegation_id: "cmd_1", status: "progress", summary: "Opening Slack…"}}
      )

      assert {:ok, _} =
               provider(call, :note, info, %{
                 "text" => "Opening Slack…",
                 "delegation_id" => "cmd_1",
                 "task_id" => "conv_direct_1"
               })

      settle_refute_receive(
        {:voice_call, :delegation,
         %{delegation_id: "cmd_1", status: "progress", summary: "Opening Slack…"}},
        30
      )

      assert {:ok, _} =
               provider(call, :fail, info, %{
                 "text" => "Slack not signed in.",
                 "delegation_id" => "cmd_1",
                 "task_id" => "conv_direct_1"
               })

      settle_receive(
        {:voice_call, :delegation,
         %{
           delegation_id: "cmd_1",
           status: "failed",
           summary: "Slack not signed in.",
           task_id: "conv_direct_1"
         }}
      )

      # 3. Definite pre-create refusal ({:fallback, ...}) falls back to Router ingress.
      DirectQccIngress.set_mode(:fallback)

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_command, %{text: "Fallback task", device_id: "dev_fallback"},
         socket}
      )

      settle_receive({:direct_qcc_dispatch, _, _, %{"delegation_id" => "cmd_2"}})

      settle_receive(
        {:router_fallback_ingress, _, content, %{"event_type" => "voice.delegation"}, _, _}
      )

      assert content =~ "Slack not signed in."
      assert content =~ "Reply to Bob"
      assert length(:binary.matches(content, "Fallback task")) == 1

      assert {:ok, _} =
               provider(call, :say, info, %{"text" => "Handled.", "delegation_id" => "cmd_2"})

      settle_receive({:voice_call, :delegation, %{delegation_id: "cmd_2", status: "done"}})

      # 3b. Indeterminate {:error, ...} NEVER falls back to Router; fails the delegation directly.
      DirectQccIngress.set_mode(:error)

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_command, %{text: "Indeterminate task", device_id: "dev_mac"},
         socket}
      )

      settle_receive({:direct_qcc_dispatch, _, _, %{"delegation_id" => "cmd_3"}})

      settle_receive(
        {:voice_call, :delegation,
         %{delegation_id: "cmd_3", status: "failed", summary: "Couldn't finish."}}
      )

      settle_refute_receive({:router_fallback_ingress, _, _, _, _, _}, 30)

      # 4. Call ending while direct dispatch is in flight cancels the orphan Task instead of reactivating.
      DirectQccIngress.set_mode({:hold, SystemsRuntime.Proc.self()})

      SystemsRuntime.Proc.send(
        call,
        {:voice_carrier, :call_command, %{text: "Orphan task", device_id: "dev_mac"}, socket}
      )

      settle_receive({:dispatch_held, worker_pid, gate_ref})
      SystemsRuntime.Proc.send(call, {:voice_carrier, :hangup, :caller_hangup, socket})
      assert settle_until(fn -> not SystemsRuntime.Proc.alive?(call) end)

      send(
        worker_pid,
        {:release, gate_ref, {:ok, %{"task_id" => "conv_orphan_1", "task_title" => "Orphan"}}}
      )

      settle_receive({:direct_qcc_cancel, _, "conv_orphan_1"})

      # 5. Early settlement / progress races before {:quick_cua_dispatched, ...} arrives.
      {:ok, %{call_id: race_call_id}} = admit(%{audio_format: :pcm16_24k, text_only?: true})
      {:ok, race_call, race_info} = SalixVoice.attach(race_call_id, SystemsRuntime.Proc.self())
      watch(race_call)
      assert settle_until(fn -> :sys.get_state(race_call, :infinity).router_call? end)

      # 5a. :complete arrives before {:quick_cua_dispatched, ...}: stays done, no orphan cancel,
      #     and a second :complete (ready_for_review -> completed) is a no-op.
      DirectQccIngress.set_mode({:hold, SystemsRuntime.Proc.self()})

      SystemsRuntime.Proc.send(
        race_call,
        {:voice_carrier, :call_command, %{text: "Fast complete", device_id: "dev_mac"}, socket}
      )

      settle_receive({:dispatch_held, p_complete, ref_complete})

      assert {:ok, _} =
               provider(race_call, :complete, race_info, %{
                 "text" => "Done fast.",
                 "delegation_id" => "cmd_1",
                 "task_id" => "conv_fast_done"
               })

      settle_receive(
        {:voice_call, :delegation,
         %{
           delegation_id: "cmd_1",
           status: "done",
           summary: "Done fast.",
           task_id: "conv_fast_done"
         }}
      )

      send(
        p_complete,
        {:release, ref_complete,
         {:ok, %{"task_id" => "conv_fast_done", "task_title" => "Fast complete"}}}
      )

      _ = :sys.get_state(race_call, :infinity)
      settle_refute_receive({:direct_qcc_cancel, _, "conv_fast_done"}, 30)

      settle_refute_receive(
        {:voice_call, :delegation, %{delegation_id: "cmd_1", status: "progress"}},
        30
      )

      # Second :complete on already-done delegation has no side effect.
      assert {:ok, _} =
               provider(race_call, :complete, race_info, %{
                 "text" => "Done again.",
                 "delegation_id" => "cmd_1",
                 "task_id" => "conv_fast_done"
               })

      settle_refute_receive(
        {:voice_call, :delegation, %{delegation_id: "cmd_1", summary: "Done again."}},
        30
      )

      # 5b. :fail arrives before {:quick_cua_dispatched, ...}: stays failed, no orphan cancel.
      SystemsRuntime.Proc.send(
        race_call,
        {:voice_carrier, :call_command, %{text: "Fast fail", device_id: "dev_fail"}, socket}
      )

      settle_receive({:dispatch_held, p_fail, ref_fail})

      assert {:ok, _} =
               provider(race_call, :fail, race_info, %{
                 "text" => "Failed fast.",
                 "delegation_id" => "cmd_2",
                 "task_id" => "conv_fast_fail"
               })

      settle_receive(
        {:voice_call, :delegation,
         %{
           delegation_id: "cmd_2",
           status: "failed",
           summary: "Failed fast.",
           task_id: "conv_fast_fail"
         }}
      )

      send(
        p_fail,
        {:release, ref_fail, {:ok, %{"task_id" => "conv_fast_fail", "task_title" => "Fast fail"}}}
      )

      _ = :sys.get_state(race_call, :infinity)
      settle_refute_receive({:direct_qcc_cancel, _, "conv_fast_fail"}, 30)

      # 5c. :note arrives before {:quick_cua_dispatched, ...}: hand_off preserves earlier summary.
      SystemsRuntime.Proc.send(
        race_call,
        {:voice_carrier, :call_command, %{text: "Fast note", device_id: "dev_note"}, socket}
      )

      settle_receive({:dispatch_held, p_note, ref_note})

      assert {:ok, _} =
               provider(race_call, :note, race_info, %{
                 "text" => "Clicking button…",
                 "delegation_id" => "cmd_3",
                 "task_id" => "conv_fast_note"
               })

      settle_receive(
        {:voice_call, :delegation,
         %{delegation_id: "cmd_3", status: "progress", summary: "Clicking button…"}}
      )

      send(
        p_note,
        {:release, ref_note, {:ok, %{"task_id" => "conv_fast_note", "task_title" => "Fast note"}}}
      )

      settle_receive(
        {:voice_call, :delegation,
         %{
           delegation_id: "cmd_3",
           status: "progress",
           summary: "Clicking button…",
           task_id: "conv_fast_note",
           task_title: "Fast note"
         }}
      )

      # 6. text_only call without authenticated user caller_user_id falls back to Router (fail-closed).
      DirectQccIngress.set_mode(:ok)

      {:ok, %{call_id: sys_call_id}} =
        admit(%{
          audio_format: :pcm16_24k,
          text_only?: true,
          principal: "api_key|key_1|tenant|ten_1"
        })

      {:ok, sys_call, _sys_info} = SalixVoice.attach(sys_call_id, SystemsRuntime.Proc.self())
      watch(sys_call)
      assert settle_until(fn -> :sys.get_state(sys_call, :infinity).router_call? end)

      SystemsRuntime.Proc.send(
        sys_call,
        {:voice_carrier, :call_command, %{text: "Unauthorized direct", device_id: "dev_mac"},
         socket}
      )

      settle_receive(
        {:router_fallback_ingress, _, content, %{"event_type" => "voice.delegation"}, _, _}
      )

      assert content =~ "Unauthorized direct"
      settle_refute_receive({:direct_qcc_dispatch, _, _, %{"text" => "Unauthorized direct"}}, 30)

      # 8. Slow/suspended CallActor does NOT false-cancel a valid Task even past the old 5s timeout:
      #    verify worker stays alive awaiting ack while CallActor is suspended and virtual clock advances 10s.
      {:ok, %{call_id: slow_call_id}} = admit(%{audio_format: :pcm16_24k, text_only?: true})
      {:ok, slow_call, slow_info} = SalixVoice.attach(slow_call_id, SystemsRuntime.Proc.self())
      watch(slow_call)
      assert settle_until(fn -> :sys.get_state(slow_call, :infinity).router_call? end)
      DirectQccIngress.set_mode({:hold, SystemsRuntime.Proc.self()})

      SystemsRuntime.Proc.send(
        slow_call,
        {:voice_carrier, :call_command, %{text: "Slow ack", device_id: "dev_mac"}, socket}
      )

      settle_receive({:dispatch_held, slow_worker, slow_ref})
      worker_mon = Process.monitor(slow_worker)
      :ok = SystemsRuntime.Server.suspend(slow_call)

      send(
        slow_worker,
        {:release, slow_ref, {:ok, %{"task_id" => "conv_slow_1", "task_title" => "Slow"}}}
      )

      # Wait until {:quick_cua_dispatched, ...} is actually queued in slow_call's mailbox
      # before advancing virtual clock past the old 5s timeout.
      assert settle_until(fn ->
               {:messages, msgs} = Process.info(slow_call, :messages)
               Enum.any?(msgs, &match?({:quick_cua_dispatched, "cmd_1", _, _, _, _}, &1))
             end)

      SystemsClock.advance(10_000)
      assert Process.alive?(slow_worker)
      settle_refute_receive({:DOWN, ^worker_mon, :process, ^slow_worker, _}, 20)
      settle_refute_receive({:direct_qcc_cancel, _, "conv_slow_1"}, 40)
      :ok = SystemsRuntime.Server.resume(slow_call)

      settle_receive({:DOWN, ^worker_mon, :process, ^slow_worker, :normal})

      settle_receive(
        {:voice_call, :delegation,
         %{delegation_id: "cmd_1", status: "progress", task_id: "conv_slow_1"}}
      )

      settle_refute_receive({:direct_qcc_cancel, _, "conv_slow_1"}, 30)

      # 9. handle_cast({:voice_provider_notify, ...}): rejects cross-group/cross-connect, settles in exact FIFO order,
      #    frees slot, and silently ignores notifications after call ends.
      SystemsRuntime.Server.cast(
        slow_call,
        {:voice_provider_notify, :complete,
         %{
           "group_id" => "grp_other",
           "connect_id" => slow_info.connect_id,
           "delegation_id" => "cmd_1",
           "task_id" => "conv_slow_1",
           "text" => "Wrong group"
         }}
      )

      SystemsRuntime.Server.cast(
        slow_call,
        {:voice_provider_notify, :complete,
         %{
           "group_id" => slow_info.group_id,
           "connect_id" => "con_other",
           "delegation_id" => "cmd_1",
           "task_id" => "conv_slow_1",
           "text" => "Wrong connect"
         }}
      )

      settle_refute_receive(
        {:voice_call, :delegation, %{delegation_id: "cmd_1", status: "done"}},
        30
      )

      SystemsRuntime.Server.cast(
        slow_call,
        {:voice_provider_notify, :note,
         %{
           "group_id" => slow_info.group_id,
           "connect_id" => slow_info.connect_id,
           "delegation_id" => "cmd_1",
           "task_id" => "conv_slow_1",
           "text" => "Step 1 via cast"
         }}
      )

      SystemsRuntime.Server.cast(
        slow_call,
        {:voice_provider_notify, :complete,
         %{
           "group_id" => slow_info.group_id,
           "connect_id" => slow_info.connect_id,
           "delegation_id" => "cmd_1",
           "task_id" => "conv_slow_1",
           "text" => "Finished via cast"
         }}
      )

      ordered =
        for _ <- 1..2 do
          settle_receive(
            {:voice_call, :delegation, %{delegation_id: "cmd_1", task_id: "conv_slow_1"} = update}
          )

          {update.status, update.summary}
        end

      assert ordered == [
               {"progress", "Step 1 via cast"},
               {"done", "Finished via cast"}
             ]

      settle_refute_receive(
        {:voice_call, :delegation, %{delegation_id: "cmd_1", task_id: "conv_slow_1"}},
        30
      )

      # 10. call.local_device late-binds local_device_id on a live call started without one,
      #     allowing immediate voice.present_file -> desktop_card.
      SystemsRuntime.Proc.send(
        slow_call,
        {:voice_carrier, :call_local_device, "dev_late_mac", socket}
      )

      assert settle_until(fn ->
               :sys.get_state(slow_call, :infinity).local_device_id == "dev_late_mac"
             end)

      # Repeated call.local_device after local_device_id is set does NOT overwrite it (fill-only).
      SystemsRuntime.Proc.send(
        slow_call,
        {:voice_carrier, :call_local_device, "dev_override_attempt", socket}
      )

      assert :sys.get_state(slow_call, :infinity).local_device_id == "dev_late_mac"

      assert {:ok, %{"ok" => true, "presented" => "desktop_card", "delivery_id" => "vf_1"}} =
               provider(slow_call, :present_file, slow_info, %{
                 "device_id" => "dev_late_mac",
                 "path" => "~/notes.txt",
                 "label" => "notes.txt",
                 "caller_user_id" => "usr_creator"
               })

      settle_receive(
        {:voice_call, :file, %{id: "vf_1", device_id: "dev_late_mac", path: "~/notes.txt"}}
      )

      # 11. Router fallback preserves voice_active_app in delegation metadata.
      DirectQccIngress.set_mode(:fallback)

      SystemsRuntime.Proc.send(
        slow_call,
        {:voice_carrier, :call_command,
         %{text: "Summarize Safari tab", device_id: "dev_fallback", active_app: "Safari"}, socket}
      )

      settle_receive(
        {:router_fallback_ingress, _, _, %{"voice_active_app" => "Safari"} = fallback_meta, _, _}
      )

      assert fallback_meta["voice_active_app"] == "Safari"

      # Cast after call disconnects/exits does not raise or emit any delegation update.
      DirectQccIngress.set_mode(:ok)
      SystemsRuntime.Proc.send(slow_call, {:voice_carrier, :disconnected, socket})
      assert settle_until(fn -> not Process.alive?(slow_call) end)

      assert :ok ==
               SystemsRuntime.Server.cast(
                 slow_call,
                 {:voice_provider_notify, :note,
                  %{
                    "group_id" => slow_info.group_id,
                    "connect_id" => slow_info.connect_id,
                    "delegation_id" => "cmd_1",
                    "task_id" => "conv_slow_1",
                    "text" => "Late note after end"
                  }}
               )

      settle_refute_receive(
        {:voice_call, :delegation, %{summary: "Late note after end"}},
        30
      )
    end

    test "text_only call skips voice preferences and Router context reads, and ends cleanly when Router identity fails" do
      defmodule TextOnlyPrefsSpy do
        def voice_preferences(_group_id, _connect_id) do
          send(SystemsRuntime.get_env(:salix_voice, :test_pid), :prefs_called)
          %{"router_calls" => true}
        end
      end

      defmodule TextOnlyPersonaSpy do
        def resolve(_group_id, opts) do
          test_pid = SystemsRuntime.get_env(:salix_voice, :test_pid)
          send(test_pid, {:persona_opts, opts})

          case SystemsRuntime.get_env(:salix_voice, :test_persona_result, :fail) do
            :ok ->
              id = %{
                name: "Router",
                agent_id: "agt_r",
                tenant_id: "ten_1",
                persona: nil,
                notes: nil,
                sections: [],
                input: []
              }

              opts[:on_identity].(id)
              {:ok, id}

            :hold_fail ->
              ref = make_ref()
              send(test_pid, {:persona_held, self(), ref})

              receive do
                {:release_persona, ^ref, reply} -> reply
              end

            :hold_forever ->
              ref = make_ref()
              send(test_pid, {:persona_held, self(), ref})

              receive do
                {:never, ^ref} -> {:error, "never"}
              end
          end
        end
      end

      prev_prefs = SystemsRuntime.get_env(:salix_voice, :preferences_mod)
      prev_persona = SystemsRuntime.get_env(:salix_voice, :persona_mod)
      SystemsRuntime.put_env(:salix_voice, :preferences_mod, TextOnlyPrefsSpy)
      SystemsRuntime.put_env(:salix_voice, :persona_mod, TextOnlyPersonaSpy)

      on_exit(fn ->
        SystemsRuntime.put_env(:salix_voice, :preferences_mod, prev_prefs)
        SystemsRuntime.put_env(:salix_voice, :persona_mod, prev_persona)
        SystemsRuntime.delete_env(:salix_voice, :test_persona_result)
      end)

      # 1. Success path: skips preferences and passes skip_context: true.
      SystemsRuntime.put_env(:salix_voice, :test_persona_result, :ok)
      {:ok, %{call_id: ok_id}} = admit(%{audio_format: :pcm16_24k, text_only?: true})
      {:ok, ok_call, _} = SalixVoice.attach(ok_id, SystemsRuntime.Proc.self())
      watch(ok_call)

      settle_receive({:persona_opts, opts})
      assert Keyword.get(opts, :skip_context) == true
      settle_refute_receive(:prefs_called, 20)
      assert settle_until(fn -> :sys.get_state(ok_call, :infinity).router_call? end)

      SystemsRuntime.Proc.send(
        ok_call,
        {:voice_carrier, :disconnected, SystemsRuntime.Proc.self()}
      )

      # 2. Failure path (gated so attach + monitor complete before failure is released):
      #    Router identity fails -> call ends cleanly with :unavailable (no zombie :live).
      SystemsRuntime.put_env(:salix_voice, :test_persona_result, :hold_fail)
      {:ok, %{call_id: fail_id}} = admit(%{audio_format: :pcm16_24k, text_only?: true})
      {:ok, fail_call, _} = SalixVoice.attach(fail_id, SystemsRuntime.Proc.self())
      fail_mon = Process.monitor(fail_call)
      settle_receive({:persona_held, fail_worker, fail_ref})
      send(fail_worker, {:release_persona, fail_ref, {:error, "router_unavailable"}})

      settle_receive({:voice_call, :end, :unavailable})
      settle_receive({:DOWN, ^fail_mon, :process, ^fail_call, _reason})
      settle_refute_receive(:prefs_called, 20)

      # 3. Deadline timeout path: profile_deadline fires without identity -> ends cleanly with :unavailable.
      SystemsRuntime.put_env(:salix_voice, :test_persona_result, :hold_forever)
      {:ok, %{call_id: to_id}} = admit(%{audio_format: :pcm16_24k, text_only?: true})
      {:ok, to_call, _} = SalixVoice.attach(to_id, SystemsRuntime.Proc.self())
      to_mon = Process.monitor(to_call)
      settle_receive({:persona_held, _to_worker, _to_ref})
      profile_ms = :sys.get_state(to_call, :infinity).timers.profile_ms
      SystemsClock.advance(profile_ms + 50)

      settle_receive({:voice_call, :end, :unavailable})
      settle_receive({:DOWN, ^to_mon, :process, ^to_call, _reason})
      settle_refute_receive(:prefs_called, 20)
    end
  end

  defp attach_telemetry do
    handler = "voice-test-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    parent = SystemsRuntime.Proc.self()

    SystemsRuntime.Telemetry.attach_many(
      handler,
      [[:salix, :voice, :call, :stop], [:salix, :voice, :delegation, :stop]],
      fn event, measurements, meta, _ ->
        SystemsRuntime.Proc.send(parent, {:telemetry, event, measurements, meta})
      end,
      nil
    )

    handler
  end

  defp attach_profile_telemetry do
    handler = "voice-profile-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    parent = SystemsRuntime.Proc.self()

    SystemsRuntime.Telemetry.attach(
      handler,
      [:salix, :voice, :profile, :stop],
      fn _event, _measurements, meta, _ ->
        SystemsRuntime.Proc.send(parent, {:profile_telemetry, meta.outcome})
      end,
      nil
    )

    handler
  end
end
