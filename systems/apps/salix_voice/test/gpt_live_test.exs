defmodule SalixVoice.Model.GptLiveTest do
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixVoice"]
  alias SalixVoice.Model.GptLive

  # A local stand-in for the GPT-Live WebSocket endpoint: it reports each
  # client frame to the test and pushes whatever server events the test sends.
  defmodule FakeServer do
    @behaviour WebSock

    @impl true
    def init(state) do
      SystemsRuntime.Proc.send(state.test, {:server_socket, SystemsRuntime.Proc.self()})
      {:ok, state}
    end

    @impl true
    def handle_in({text, [opcode: :text]}, state) do
      SystemsRuntime.Proc.send(state.test, {:client_event, Jason.decode!(text)})
      {:ok, state}
    end

    @impl true
    def handle_info({:push, event}, state), do: {:push, {:text, Jason.encode!(event)}, state}
    def handle_info(:drop, state), do: {:stop, :normal, state}

    @impl true
    def terminate(_reason, _state), do: :ok
  end

  defmodule Endpoint do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, test: test) do
      SystemsRuntime.Proc.send(
        test,
        {:upgrade, conn.request_path, get_req_header(conn, "authorization")}
      )

      conn
      |> WebSockAdapter.upgrade(FakeServer, %{test: test}, timeout: 30_000)
      |> halt()
    end
  end

  setup do
    listener =
      start_supervised!(
        {Bandit,
         plug: {Endpoint, test: SystemsRuntime.Proc.self()},
         port: 0,
         ip: {127, 0, 0, 1},
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(listener)
    %{url: "ws://127.0.0.1:#{port}/v1/live/sessions"}
  end

  defp start_model(url, format, extra_settings \\ %{}) do
    SystemsRuntime.Proc.trap_exit(true)
    ref = SystemsRuntime.Proc.make_ref()

    {:ok, pid} =
      GptLive.start_link(%{
        owner: SystemsRuntime.Proc.self(),
        ref: ref,
        audio_format: format,
        instructions: "Be brief.",
        settings:
          Map.merge(%{"gpt_live_url" => url, "openai_api_key" => "sk-test"}, extra_settings)
      })

    settle_receive({:upgrade, "/v1/live/sessions", ["Bearer sk-test"]})
    settle_receive({:server_socket, server})
    {pid, ref, server}
  end

  describe "account refusals" do
    setup %{url: url} do
      {pid, ref, server} = start_model(url, :pcmu_8k)
      owner = SystemsRuntime.Proc.self()
      id = {__MODULE__, ref}

      :ok =
        SystemsRuntime.Telemetry.attach(
          id,
          [:salix, :platform_service, :failure],
          fn _, _, metadata, _ ->
            if SystemsRuntime.Proc.self() == pid,
              do: SystemsRuntime.Proc.send(owner, {:refusal, metadata})
          end,
          nil
        )

      on_exit(fn -> SystemsRuntime.Telemetry.detach(id) end)

      push_error = fn error ->
        SystemsRuntime.Proc.send(server, {:push, %{"type" => "error", "error" => error}})
        settle_receive({:voice_model, ^ref, {:error, ^error}})
      end

      %{push_error: push_error, pid: pid}
    end

    test "reports each quota or credential error once by code or type", %{
      push_error: push,
      pid: pid
    } do
      for {error, reason} <- [
            {%{"code" => "insufficient_quota"}, "quota_exhausted"},
            {%{"type" => "insufficient_quota"}, "quota_exhausted"},
            {%{"code" => "invalid_api_key"}, "credentials_rejected"},
            {%{"type" => "invalid_api_key"}, "credentials_rejected"},
            {%{"type" => "billing_hard_limit_reached", "code" => "invalid_api_key"},
             "quota_exhausted"}
          ] do
        push.(error)
        assert_received {:refusal, %{service: "openai_voice", reason: ^reason}}
        refute_received {:refusal, _}
      end

      GptLive.close(pid)
    end

    test "ignores ordinary voice errors", %{push_error: push, pid: pid} do
      push.(%{"code" => "invalid_audio", "type" => "invalid_request_error"})
      refute_received {:refusal, _}
      GptLive.close(pid)
    end
  end

  test "session.start requests client delegation and mu-law audio, then events normalize", %{
    url: url
  } do
    {pid, ref, server} = start_model(url, :pcmu_8k, %{"gpt_live_voice" => "marin"})

    settle_receive({:client_event, start})

    assert start == %{
             "type" => "session.start",
             "session" => %{
               "model" => "gpt-live-1.2",
               "instructions" => "Be brief.",
               "delegation" => %{"type" => "client"},
               "audio" => %{
                 "format" => %{"type" => "audio/pcmu", "rate" => 8000},
                 "output" => %{"voice" => "marin"}
               }
             }
           }

    SystemsRuntime.Proc.send(
      server,
      {:push,
       %{
         "type" => "session.started",
         "session" => %{"id" => "sess_123", "model" => "gpt-live-1.2"}
       }}
    )

    settle_receive({:voice_model, ^ref, {:started, "sess_123"}})
    GptLive.send_audio(pid, <<1, 2, 3>>)
    settle_receive({:client_event, %{"type" => "session.input_audio.append", "audio" => "AQID"}})
    GptLive.append(pid, :commentary, "item_delegation_123", "Paris is sunny.")

    settle_receive(
      {:client_event,
       %{
         "type" => "session.commentary.append",
         "delegation_id" => "item_delegation_123",
         "content" => "Paris is sunny.",
         "event_id" => _
       }}
    )

    GptLive.append(pid, :thinking, nil, "Still checking.")

    settle_receive(
      {:client_event,
       %{
         "type" => "session.thinking.append",
         "delegation_id" => nil,
         "content" => "Still checking."
       }}
    )

    GptLive.append(pid, :instructions, nil, "End the call now.")
    settle_receive({:client_event, %{"type" => "session.instructions.append"}})
    # The live service sends output audio without timing; the output
    # transcript carries the agent's speech timeline.
    SystemsRuntime.Proc.send(
      server,
      {:push, %{"type" => "session.output_audio.delta", "delta" => Base.encode64(<<9, 9>>)}}
    )

    settle_receive({:voice_model, ^ref, {:audio, <<9, 9>>}})

    SystemsRuntime.Proc.send(
      server,
      {:push,
       %{
         "type" => "session.output_transcript.delta",
         "delta" => "Let me explain.",
         "start_ms" => 0,
         "end_ms" => 2_000
       }}
    )

    settle_receive({:voice_model, ^ref, {:output_transcript, "Let me explain.", true}})
    # The caller speaks at 1.5 s while agent speech runs to 2 s: a barge-in,
    # reported once for this output run.
    for {delta, start_ms} <- [{"wait", 1_500}, {"please", 1_700}] do
      SystemsRuntime.Proc.send(
        server,
        {:push,
         %{
           "type" => "session.input_transcript.delta",
           "delta" => delta,
           "start_ms" => start_ms,
           "end_ms" => start_ms + 200
         }}
      )
    end

    settle_receive({:voice_model, ^ref, :speech_started})
    settle_receive({:voice_model, ^ref, {:input_transcript, "wait", true, 1_500}})
    settle_receive({:voice_model, ^ref, {:input_transcript, "please", true, 1_700}})
    refute_received {:voice_model, ^ref, :speech_started}

    SystemsRuntime.Proc.send(
      server,
      {:push,
       %{
         "type" => "session.output_transcript.delta",
         "delta" => "Sure.",
         "start_ms" => 0,
         "end_ms" => 500
       }}
    )

    settle_receive({:voice_model, ^ref, {:output_transcript, "Sure.", true}})

    SystemsRuntime.Proc.send(
      server,
      {:push,
       %{
         "type" => "session.delegation.created",
         "offset_ms" => 1_000,
         "delegation" => %{
           "id" => "item_delegation_123",
           "type" => "delegation",
           "target" => "client"
         }
       }}
    )

    settle_receive({:voice_model, ^ref, {:delegation, "item_delegation_123", 1_000}})

    SystemsRuntime.Proc.send(
      server,
      {:push,
       %{
         "type" => "error",
         "error" => %{
           "type" => "invalid_request_error",
           "code" => "invalid_audio",
           "message" => "odd"
         }
       }}
    )

    settle_receive({:voice_model, ^ref, {:error, %{"code" => "invalid_audio"}}})

    SystemsRuntime.Proc.send(
      server,
      {:push, %{"type" => "session.usage.updated", "usage" => %{"seconds" => 12}}}
    )

    GptLive.close(pid)
    settle_receive({:client_event, %{"type" => "session.close"}})

    SystemsRuntime.Proc.send(
      server,
      {:push,
       %{
         "type" => "session.closed",
         "reason" => "close_requested",
         "usage" => %{"seconds" => 128}
       }}
    )

    settle_receive({:voice_model, ^ref, {:closed, "close_requested", %{"seconds" => 128}}})
    settle_receive({:EXIT, ^pid, _reason})
    refute_received {:voice_model, ^ref, {:closed, _, _}}
  end

  # Timings from a live GPT-Live session: the service delivers the agent's
  # transcript about a second after its timeline position, so a caller who
  # talks over queued agent audio can start after the last agent fragment
  # already received ends.
  test "barge-in: a caller fragment starting after the agent's run began clears playback once",
       %{url: url} do
    {_pid, ref, server} = start_model(url, :pcm16_24k)
    push = fn event -> SystemsRuntime.Proc.send(server, {:push, event}) end

    output = fn delta, start_ms ->
      %{
        "type" => "session.output_transcript.delta",
        "delta" => delta,
        "start_ms" => start_ms,
        "end_ms" => start_ms + 200
      }
    end

    input = fn delta, start_ms ->
      %{
        "type" => "session.input_transcript.delta",
        "delta" => delta,
        "start_ms" => start_ms,
        "end_ms" => start_ms + 200
      }
    end

    push.(input.(" Roman Empire", 3_200))
    push.(output.(" Sure,", 6_600))
    # The tail of the caller's own question is transcribed after the agent's
    # first words, but it started before them: not a barge-in.
    push.(input.(" in detail", 6_000))
    push.(output.(" there's a lot", 7_000))
    push.(output.(" [laugh]", 8_800))

    settle_receive({:voice_model, ^ref, {:input_transcript, " in detail", true, 6_000}})
    settle_receive({:voice_model, ^ref, {:output_transcript, " [laugh]", true}})
    refute_received {:voice_model, ^ref, :speech_started}

    push.(input.(" Wait", 9_400))
    push.(input.(", stop", 10_400))

    settle_receive({:voice_model, ^ref, :speech_started})
    settle_receive({:voice_model, ^ref, {:input_transcript, ", stop", true, 10_400}})
    refute_received {:voice_model, ^ref, :speech_started}

    # The agent answers while the caller finishes the sentence: the caller's
    # next word continues the utterance, so it is not a barge-in.
    push.(input.(" of", 12_600))
    push.(output.(" Sure, that's", 13_000))
    push.(input.(" France", 13_000))
    settle_receive({:voice_model, ^ref, {:input_transcript, " France", true, 13_000}})
    refute_received {:voice_model, ^ref, :speech_started}

    # A new caller utterance during that run is.
    push.(input.(" Thanks", 14_000))
    settle_receive({:voice_model, ^ref, :speech_started})
  end

  test "barge-in: filler sounds and clicks do not cut the agent off; one Chinese word does",
       %{url: url} do
    {_pid, ref, server} = start_model(url, :pcm16_24k)
    push = fn event -> SystemsRuntime.Proc.send(server, {:push, event}) end

    fragment = fn type, delta, start_ms, ms ->
      %{"type" => type, "delta" => delta, "start_ms" => start_ms, "end_ms" => start_ms + ms}
    end

    push.(fragment.("session.output_transcript.delta", " Here is the plan.", 1_000, 150))
    # Filler sounds and punctuation, each a new utterance: not interruptions.
    for {delta, at} <- [{"嗯", 1_500}, {" …", 2_500}, {"Mm.", 3_500}, {" uh, hmm", 4_500}],
        do: push.(fragment.("session.input_transcript.delta", delta, at, 150))

    settle_receive({:voice_model, ^ref, {:input_transcript, " uh, hmm", true, 4_500}})
    refute_received {:voice_model, ^ref, :speech_started}

    # "Stop" in Chinese is one character.
    push.(fragment.("session.input_transcript.delta", "停", 5_500, 150))
    settle_receive({:voice_model, ^ref, :speech_started})

    # In the next run a lone short letter (a click) is not speech, until the
    # utterance lasts 350 ms.
    push.(fragment.("session.output_transcript.delta", " Sure.", 6_000, 150))
    push.(fragment.("session.input_transcript.delta", "s", 6_500, 100))
    settle_receive({:voice_model, ^ref, {:input_transcript, "s", true, 6_500}})
    refute_received {:voice_model, ^ref, :speech_started}
    push.(fragment.("session.input_transcript.delta", ".", 6_700, 200))
    settle_receive({:voice_model, ^ref, :speech_started})

    # Two letters are speech at once.
    push.(fragment.("session.output_transcript.delta", " Okay.", 8_000, 150))
    push.(fragment.("session.input_transcript.delta", "No", 8_500, 100))
    settle_receive({:voice_model, ^ref, :speech_started})
  end

  test "caller audio goes out in 40 ms appends; a short tail is sent within 40 ms and before close",
       %{url: url} do
    {pid, _ref, _server} = start_model(url, :pcm16_24k)
    settle_receive({:client_event, %{"type" => "session.start"}})

    # Two 20 ms frames of PCM16 24 kHz (960 bytes each) make one append.
    a = :binary.copy(<<1>>, 960)
    b = :binary.copy(<<2>>, 960)
    GptLive.send_audio(pid, a)
    GptLive.send_audio(pid, b)
    settle_receive({:client_event, %{"type" => "session.input_audio.append", "audio" => both}})
    assert Base.decode64!(both) == a <> b

    # A lone frame waits for the flush timer, not for the next frame.
    GptLive.send_audio(pid, a)
    settle_receive({:client_event, %{"type" => "session.input_audio.append", "audio" => tail}})
    assert Base.decode64!(tail) == a

    # Held audio goes out before session.close.
    GptLive.send_audio(pid, b)
    GptLive.close(pid)
    settle_receive({:client_event, %{"type" => "session.input_audio.append", "audio" => last}})
    assert Base.decode64!(last) == b
    settle_receive({:client_event, %{"type" => "session.close"}})
  end

  test "PCM16 24 kHz uses the service default format; a lost transport reports last usage", %{
    url: url
  } do
    {pid, ref, server} = start_model(url, :pcm16_24k)

    settle_receive({:client_event, %{"type" => "session.start", "session" => session}})
    refute Map.has_key?(session, "audio")

    SystemsRuntime.Proc.send(
      server,
      {:push, %{"type" => "session.started", "session" => %{"id" => "sess_2"}}}
    )

    settle_receive({:voice_model, ^ref, {:started, "sess_2"}})

    SystemsRuntime.Proc.send(
      server,
      {:push, %{"type" => "session.usage.updated", "usage" => %{"seconds" => 30}}}
    )

    SystemsRuntime.Proc.send(server, :drop)

    settle_receive({:voice_model, ^ref, {:closed, "connection_lost", %{"seconds" => 30}}})
    settle_receive({:EXIT, ^pid, _reason})
  end

  test "a Group's voice replaces the platform voice; history and the greeting open the session" do
    session =
      GptLive.session_config(%{
        audio_format: :pcm16_24k,
        instructions: "You are Dot.",
        settings: %{"gpt_live_voice" => "marin"},
        voice: %{"id" => "voice_dot"},
        input: [
          %{"role" => "user", "text" => "Book the dentist."},
          %{"role" => "assistant", "text" => "Booked."},
          %{"role" => "developer", "text" => "Greet the caller now."}
        ]
      })

    assert session["audio"] == %{"output" => %{"voice" => %{"id" => "voice_dot"}}}

    assert session["input"] == [
             %{
               "type" => "message",
               "role" => "user",
               "content" => [%{"type" => "input_text", "text" => "Book the dentist."}]
             },
             %{
               "type" => "message",
               "role" => "assistant",
               "content" => [%{"type" => "output_text", "text" => "Booked."}]
             },
             %{
               "type" => "message",
               "role" => "developer",
               "content" => [%{"type" => "input_text", "text" => "Greet the caller now."}]
             }
           ]

    preset =
      GptLive.session_config(%{
        audio_format: :pcm16_24k,
        instructions: "Be brief.",
        settings: %{"gpt_live_voice" => "marin"},
        voice: "quartz",
        input: []
      })

    assert preset["audio"] == %{"output" => %{"voice" => "quartz"}}
    refute Map.has_key?(preset, "input")
  end

  test "the model key is not in the adapter's state or status", %{url: url} do
    {pid, _ref, _server} = start_model(url, :pcmu_8k)

    refute inspect(:sys.get_state(pid, :infinity)) =~ "sk-test"
    refute inspect(:sys.get_status(pid)) =~ "sk-test"
  end

  test "an unreachable endpoint reports an error and a close" do
    SystemsRuntime.Proc.trap_exit(true)
    ref = SystemsRuntime.Proc.make_ref()

    {:ok, pid} =
      GptLive.start_link(%{
        owner: SystemsRuntime.Proc.self(),
        ref: ref,
        audio_format: :pcmu_8k,
        instructions: "x",
        settings: %{
          "gpt_live_url" => "ws://127.0.0.1:1/v1/live/sessions",
          "openai_api_key" => "k"
        }
      })

    settle_receive({:voice_model, ^ref, {:error, {:disconnected, _}}})
    settle_receive({:voice_model, ^ref, {:closed, "connection_lost", %{}}})
    settle_receive({:EXIT, ^pid, _})
  end
end
