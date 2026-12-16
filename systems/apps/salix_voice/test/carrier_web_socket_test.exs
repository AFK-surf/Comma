defmodule SalixVoice.Carrier.WebSocketTest do
  use SystemsClock.Case, async: true

  alias SalixVoice.Carrier.{Pacing, WebSocket}

  defp started(format) do
    start =
      Jason.encode!(%{
        "type" => "session.start",
        "audio_format" => format,
        "client" => "comma-voice/1"
      })

    {:ok, [{:start, _}], state} = WebSocket.decode({:text, start}, WebSocket.new())
    state
  end

  describe "comma.voice.v1 framing" do
    test "session.start opens the session and fixes the audio format" do
      start =
        Jason.encode!(%{
          "type" => "session.start",
          "audio_format" => "pcm16_24k",
          "client" => "comma-voice/1",
          "display_name" => " Ada ",
          "future_field" => true
        })

      assert {:ok, [{:start, info}], state} = WebSocket.decode({:text, start}, WebSocket.new())

      assert info == %{
               audio_format: :pcm16_24k,
               client: "comma-voice/1",
               display_name: "Ada",
               local_device_id: nil,
               text_only?: false
             }

      # Only a literal `true` asks for the text-only channel; anything else is an ordinary call.
      for {value, text_only?} <- [{true, true}, {false, false}, {"true", false}, {1, false}] do
        frame =
          Jason.encode!(%{
            "type" => "session.start",
            "audio_format" => "pcm16_24k",
            "client" => "comma-desktop/1",
            "text_only" => value
          })

        assert {:ok, [{:start, %{text_only?: ^text_only?}}], _} =
                 WebSocket.decode({:text, frame}, WebSocket.new())
      end

      assert {:ok, [{:audio, <<1, 2, 3, 4>>}], _} =
               WebSocket.decode({:binary, <<1, 2, 3, 4>>}, state)
    end

    test "wrong order, bad start and oversized or odd audio are bad frames (close 4400)" do
      state = WebSocket.new()
      assert {:error, {:bad_frame, _}} = WebSocket.decode({:binary, <<0>>}, state)

      assert {:error, {:bad_frame, _}} =
               WebSocket.decode({:text, ~s({"type":"session.end"})}, state)

      assert {:error, {:bad_frame, _}} =
               WebSocket.decode(
                 {:text, ~s({"type":"session.start","audio_format":"opus","client":"x"})},
                 state
               )

      assert {:error, {:bad_frame, _}} = WebSocket.decode({:text, "[]"}, state)

      pcmu = started("pcmu_8k")

      assert {:ok, [{:audio, _}], _} =
               WebSocket.decode({:binary, :binary.copy(<<0>>, 16_384)}, pcmu)

      assert {:error, {:bad_frame, _}} =
               WebSocket.decode({:binary, :binary.copy(<<0>>, 16_385)}, pcmu)

      assert {:error, {:bad_frame, _}} =
               WebSocket.decode(
                 {:text, ~s({"type":"session.start","audio_format":"pcmu_8k","client":"x"})},
                 pcmu
               )

      assert {:error, {:bad_frame, _}} =
               WebSocket.decode({:binary, <<1, 2, 3>>}, started("pcm16_24k"))

      assert WebSocket.close_code(:bad_frame) == 4400
    end

    test "client control messages and unknown types" do
      state = started("pcmu_8k")

      assert {:ok, [{:mark_played, "m1"}], _} =
               WebSocket.decode({:text, ~s({"type":"output.played","name":"m1"})}, state)

      assert {:ok, [{:hangup, :caller_hangup}], _} =
               WebSocket.decode({:text, ~s({"type":"session.end"})}, state)

      assert {:ok, [], ^state} = WebSocket.decode({:text, ~s({"type":"later.feature"})}, state)

      # Playback metrics keep whole non-negative numbers; malformed ones are ignored.
      assert {:ok, [{:metrics, %{underruns: 2, jitter_ms: 18, rtt_ms: 62}}], _} =
               WebSocket.decode(
                 {:text,
                  ~s({"type":"client.metrics","underruns":2,"jitter_ms":18.7,"buffer_ms":-1,"rtt_ms":62})},
                 state
               )

      assert {:ok, [], _} =
               WebSocket.decode({:text, ~s({"type":"client.metrics","underruns":"x"})}, state)
    end

    test "call.task_cancelled decodes a bounded delegation and Task id after the start, and ignores anything else" do
      frame = fn fields ->
        {:text, Jason.encode!(Map.put(fields, "type", "call.task_cancelled"))}
      end

      assert {:error, {:bad_frame, _}} =
               WebSocket.decode(
                 frame.(%{"delegation_id" => "cmd_1", "task_id" => "tsk_1"}),
                 WebSocket.new()
               )

      state = started("pcm16_24k")

      assert {:ok, [{:task_cancelled, %{delegation_id: "cmd_1", task_id: "tsk_1"}}], ^state} =
               WebSocket.decode(
                 frame.(%{"delegation_id" => " cmd_1 ", "task_id" => "  tsk_1  "}),
                 state
               )

      for bad <- ["", "   ", 7, nil, String.duplicate("t", 257)],
          fields <- [
            %{"delegation_id" => "cmd_1", "task_id" => bad},
            %{"delegation_id" => bad, "task_id" => "tsk_1"}
          ] do
        assert {:ok, [], ^state} = WebSocket.decode(frame.(fields), state)
      end

      assert {:ok, [], ^state} = WebSocket.decode(frame.(%{"task_id" => "tsk_1"}), state)
      assert {:ok, [], ^state} = WebSocket.decode(frame.(%{"delegation_id" => "cmd_1"}), state)
    end

    test "call.mode and call.command decode, sanitize and encode" do
      await = WebSocket.new()

      assert {:error, {:bad_frame, _}} =
               WebSocket.decode({:text, ~s({"type":"call.mode","mode":"cua"})}, await)

      assert {:error, {:bad_frame, _}} =
               WebSocket.decode({:text, ~s({"type":"call.command","text":"open safari"})}, await)

      state = started("pcm16_24k")

      assert {:ok, [{:call_mode, %{mode: :cua, device_id: "dev_mac"}}], ^state} =
               WebSocket.decode(
                 {:text, ~s({"type":"call.mode","mode":"cua","device_id":" dev_mac "})},
                 state
               )

      assert {:ok, [{:call_mode, %{mode: :voice, device_id: nil}}], ^state} =
               WebSocket.decode({:text, ~s({"type":"call.mode","mode":"voice"})}, state)

      over_dev = String.duplicate("d", 129)

      assert {:ok, [], ^state} =
               WebSocket.decode(
                 {:text,
                  Jason.encode!(%{
                    "type" => "call.mode",
                    "mode" => "cua",
                    "device_id" => over_dev
                  })},
                 state
               )

      assert {:ok, [], ^state} =
               WebSocket.decode(
                 {:text, ~s({"type":"call.mode","mode":"cua","device_id":"bad id;rm"})},
                 state
               )

      assert {:ok, [], ^state} =
               WebSocket.decode(
                 {:text, ~s({"type":"call.mode","mode":"cua","device_id":""})},
                 state
               )

      assert {:ok, [], ^state} =
               WebSocket.decode(
                 {:text, ~s({"type":"call.command","text":"open safari","device_id":"bad id"})},
                 state
               )

      assert {:ok, [], ^state} =
               WebSocket.decode(
                 {:text, ~s({"type":"call.mode","mode":"cua","device_id":null})},
                 state
               )

      assert {:ok, [], ^state} =
               WebSocket.decode(
                 {:text, ~s({"type":"call.command","text":"open safari","device_id":null})},
                 state
               )

      assert {:ok, [], ^state} =
               WebSocket.decode({:text, ~s({"type":"call.mode","mode":"invalid"})}, state)

      assert {:ok,
              [
                {:call_command,
                 %{text: "find report.pdf", device_id: "dev_mac", active_app: "Finder"}}
              ], ^state} =
               WebSocket.decode(
                 {:text,
                  ~s({"type":"call.command","text":"  find report.pdf  ","device_id":"dev_mac","active_app":"  Finder  "})},
                 state
               )

      # Control characters and newlines in active_app are normalized to spaces.
      assert {:ok, [{:call_command, %{text: "open", active_app: "Slack App"}}], ^state} =
               WebSocket.decode(
                 {:text,
                  Jason.encode!(%{
                    "type" => "call.command",
                    "text" => "open",
                    "active_app" => "  Slack\r\n\tApp\x00 "
                  })},
                 state
               )

      # Malformed or oversized active_app is silently dropped as nil without rejecting the command.
      for bad_app <- ["   ", String.duplicate("a", 129), 42, nil] do
        frame =
          Jason.encode!(%{
            "type" => "call.command",
            "text" => "open mail",
            "active_app" => bad_app
          })

        assert {:ok, [{:call_command, %{text: "open mail", active_app: nil}}], ^state} =
                 WebSocket.decode({:text, frame}, state)
      end

      assert {:ok, [], ^state} =
               WebSocket.decode({:text, ~s({"type":"call.command","text":"   "})}, state)

      # The client's own id goes with the command; one that is not an id refuses it.
      assert {:ok, [{:call_command, %{text: "open mail", client_request_id: "req-1.a:b"}}],
              ^state} =
               WebSocket.decode(
                 {:text,
                  ~s({"type":"call.command","text":"open mail","client_request_id":"req-1.a:b"})},
                 state
               )

      for bad <- [~s("bad id"), ~s(""), "7", ~s(") <> String.duplicate("r", 65) <> ~s(")] do
        assert {:ok, [], ^state} =
                 WebSocket.decode(
                   {:text, ~s({"type":"call.command","text":"go","client_request_id":#{bad}})},
                   state
                 )
      end

      assert {[{:text, updated}], ^state} =
               WebSocket.encode(
                 {:delegation,
                  %{delegation_id: "cmd_1", status: "progress", client_request_id: "req-1"}},
                 state
               )

      assert Jason.decode!(updated) == %{
               "type" => "delegation.updated",
               "delegation_id" => "cmd_1",
               "status" => "progress",
               "client_request_id" => "req-1"
             }

      over_cmd = String.duplicate("a", 4_097)

      assert {:ok, [], ^state} =
               WebSocket.decode(
                 {:text, Jason.encode!(%{"type" => "call.command", "text" => over_cmd})},
                 state
               )

      assert {[{:text, mode_cua}], ^state} =
               WebSocket.encode({:call_mode, :cua, "dev_mac"}, state)

      assert Jason.decode!(mode_cua) == %{
               "type" => "call.mode",
               "mode" => "cua",
               "device_id" => "dev_mac"
             }

      assert {[{:text, mode_voice}], ^state} = WebSocket.encode({:call_mode, :voice, nil}, state)
      assert Jason.decode!(mode_voice) == %{"type" => "call.mode", "mode" => "voice"}

      # call.local_device late-binds local_device_id on a live call; malformed values are ignored.
      assert {:ok, [{:call_local_device, "dev_late_1"}], ^state} =
               WebSocket.decode(
                 {:text, ~s({"type":"call.local_device","local_device_id":" dev_late_1 "})},
                 state
               )

      for bad <- [
            ~s(""),
            ~s("bad id"),
            "42",
            "null",
            ~s(") <> String.duplicate("x", 129) <> ~s(")
          ] do
        assert {:ok, [], ^state} =
                 WebSocket.decode(
                   {:text, ~s({"type":"call.local_device","local_device_id":#{bad}})},
                   state
                 )
      end

      assert {:ok, [], ^state} =
               WebSocket.decode({:text, ~s({"type":"call.local_device"})}, state)
    end

    test "session.resume is the other first frame; it needs a token" do
      resume =
        Jason.encode!(%{
          "type" => "session.resume",
          "resume_token" => "vc_1.secret",
          "audio_format" => "pcm16_24k",
          "client" => "comma-desktop/1"
        })

      assert {:ok, [{:resume, info}], state} = WebSocket.decode({:text, resume}, WebSocket.new())

      assert info == %{
               audio_format: :pcm16_24k,
               client: "comma-desktop/1",
               resume_token: "vc_1.secret",
               local_device_id: nil
             }

      assert {:error, {:bad_frame, _}} = WebSocket.decode({:text, resume}, state)

      assert {:error, {:bad_frame, _}} =
               WebSocket.decode(
                 {:text, ~s({"type":"session.resume","audio_format":"pcm16_24k","client":"x"})},
                 WebSocket.new()
               )

      assert WebSocket.close_code(:resume_expired) == 4404
    end

    test "local_device_id on session.start and session.resume is optional and validated" do
      base = %{
        "audio_format" => "pcmu_8k",
        "client" => "comma-desktop/1",
        "resume_token" => "vc_1.s"
      }

      for type <- ["session.start", "session.resume"] do
        frame = &Jason.encode!(Map.merge(base, Map.put(&1, "type", type)))

        assert {:ok, [{_, %{local_device_id: "dev_mac"}}], _} =
                 WebSocket.decode(
                   {:text, frame.(%{"local_device_id" => " dev_mac "})},
                   WebSocket.new()
                 )

        assert {:ok, [{_, %{local_device_id: nil}}], _} =
                 WebSocket.decode({:text, frame.(%{"local_device_id" => nil})}, WebSocket.new())

        for bad <- ["", "dev/../x", String.duplicate("a", 129), 7] do
          assert {:error, {:bad_frame, _}} =
                   WebSocket.decode({:text, frame.(%{"local_device_id" => bad})}, WebSocket.new())
        end
      end
    end

    test "call.file encodes the card with an optional label" do
      file = %{id: "vf_1", device_id: "dev_mac", path: "/Users/lin/Desktop/a.zip"}

      assert {[{:text, json}], _} = WebSocket.encode({:file, file}, WebSocket.new())

      assert Jason.decode!(json) == %{
               "type" => "call.file",
               "id" => "vf_1",
               "device_id" => "dev_mac",
               "path" => "/Users/lin/Desktop/a.zip"
             }

      assert {[{:text, json}], _} =
               WebSocket.encode({:file, Map.put(file, :label, "a.zip")}, WebSocket.new())

      assert Jason.decode!(json)["label"] == "a.zip"
    end

    test "server messages encode to documented JSON and audio splits at 16 KB" do
      state = started("pcmu_8k")

      assert {[{:text, json}], _} =
               WebSocket.encode(
                 {:started, %{call_id: "vc_1", audio_format: :pcmu_8k, max_duration_s: 1800}},
                 state
               )

      assert Jason.decode!(json) == %{
               "type" => "session.started",
               "call_id" => "vc_1",
               "audio_format" => "pcmu_8k",
               "max_duration_s" => 1800,
               "resumed" => false
             }

      assert {[{:text, json}], _} =
               WebSocket.encode(
                 {:started,
                  %{
                    call_id: "vc_1",
                    audio_format: :pcmu_8k,
                    max_duration_s: 1800,
                    agent_name: "Dot",
                    router_call: true,
                    resume_token: "vc_1.secret",
                    resumed: true
                  }},
                 state
               )

      assert %{
               "agent_name" => "Dot",
               "router_call" => true,
               "resume_token" => "vc_1.secret",
               "resumed" => true
             } = Jason.decode!(json)

      assert {[{:text, identity}], _} = WebSocket.encode({:identity, "Dot", true}, state)

      assert Jason.decode!(identity) == %{
               "type" => "call.identity",
               "agent_name" => "Dot",
               "router_call" => true
             }

      assert {[{:text, call_state}], _} = WebSocket.encode({:call_state, :working}, state)
      assert Jason.decode!(call_state) == %{"type" => "call.state", "state" => "working"}

      update = %{delegation_id: "dlg_1", status: "progress", summary: "Checking.", task_id: nil}
      assert {[{:text, delegation}], _} = WebSocket.encode({:delegation, update}, state)

      # Empty optional fields are left out.
      assert Jason.decode!(delegation) == %{
               "type" => "delegation.updated",
               "delegation_id" => "dlg_1",
               "status" => "progress",
               "summary" => "Checking."
             }

      {frames, _} = WebSocket.encode({:audio, :binary.copy(<<7>>, 40_000)}, state)
      assert Enum.map(frames, fn {:binary, bin} -> byte_size(bin) end) == [16_384, 16_384, 7_232]

      assert {[{:text, clear}], _} = WebSocket.encode(:clear, state)
      assert Jason.decode!(clear) == %{"type" => "output.clear"}

      assert {[{:text, mark}], _} = WebSocket.encode({:mark, "m9"}, state)
      assert Jason.decode!(mark) == %{"type" => "output.mark", "name" => "m9"}

      assert {[{:text, transcript}], _} =
               WebSocket.encode({:transcript, :agent, "Hello", true}, state)

      assert Jason.decode!(transcript) == %{
               "type" => "transcript",
               "role" => "agent",
               "text" => "Hello",
               "final" => true
             }

      assert {[{:text, ended}], _} = WebSocket.encode({:end, :busy, 0}, state)

      assert Jason.decode!(ended) == %{
               "type" => "session.ended",
               "reason" => "busy",
               "duration_s" => 0
             }

      assert {[{:text, error}], _} = WebSocket.encode({:error, 4409, "busy"}, state)
      assert Jason.decode!(error) == %{"type" => "error", "code" => 4409, "message" => "busy"}

      assert {[{:text, error}], _} = WebSocket.encode({:error, :revoked, "key revoked"}, state)
      assert %{"code" => 4401} = Jason.decode!(error)
    end

    test "close codes follow the documented table" do
      assert WebSocket.close_code(:caller_hangup) == 1000
      assert WebSocket.close_code(:max_duration) == 1000
      assert WebSocket.close_code(:too_fast) == 4400
      assert WebSocket.close_code(:revoked) == 4401
      assert WebSocket.close_code(:start_timeout) == 4408
      assert WebSocket.close_code(:idle_timeout) == 4408
      assert WebSocket.close_code(:busy) == 4409
      assert WebSocket.close_code(:slow_reader) == 4410
      assert WebSocket.close_code(:draining) == 4503
      assert WebSocket.close_code(:model_error) == 4503
    end
  end

  describe "pacing" do
    test "caller audio at real time passes; sustained 1.5x real time is refused" do
      # pcmu_8k: 160 bytes per 20 ms frame.
      steady =
        Enum.reduce(0..2_999, {:ok, Pacing.inbound(:pcmu_8k)}, fn i, {:ok, pacer} ->
          Pacing.ingest(pacer, 160, i * 20)
        end)

      assert {:ok, _} = steady

      fast =
        Enum.reduce_while(0..2_999, Pacing.inbound(:pcmu_8k), fn i, pacer ->
          # 1.5x real time: a 20 ms frame every 13 ms.
          case Pacing.ingest(pacer, 160, i * 13) do
            {:ok, pacer} -> {:cont, pacer}
            {:error, :too_fast} -> {:halt, {:too_fast, i * 13}}
          end
        end)

      # 5 s of credit spent at 0.25 s per second.
      assert {:too_fast, at_ms} = fast
      assert at_ms >= 15_000 and at_ms <= 20_000
    end

    test "buffered caller audio after a network stall is a catch-up, not too fast" do
      frames = fn pacer, range, at -> Enum.reduce(range, pacer, &ok!(&2, 160, at.(&1))) end

      # 8 s at real time, nothing for 2 s, then the 2 s held in the client's
      # send buffer in one burst, then real time again for 20 s.
      pacer = frames.(Pacing.inbound(:pcmu_8k), 0..399, &(&1 * 20))
      pacer = frames.(pacer, 400..499, fn _ -> 10_000 end)
      pacer = frames.(pacer, 500..1_499, &(&1 * 20))

      # A 4 s stall later in the call, such as a grown Android TCP send
      # buffer, is tolerated the same way.
      pacer = frames.(pacer, 1_500..1_699, fn _ -> 34_000 end)
      _pacer = frames.(pacer, 1_700..2_699, &(&1 * 20))

      # More than 5 s at once is refused.
      assert {:error, :too_fast} = Pacing.ingest(Pacing.inbound(:pcmu_8k), 40_001, 0)
    end

    test "agent audio is written at most the lead ahead and a silent client is a slow reader" do
      frame = :binary.copy(<<0>>, 800)

      out =
        Enum.reduce(1..30, Pacing.outbound(:pcmu_8k), fn _, out -> Pacing.push(out, frame) end)

      # 30 x 100 ms held; only 1,200 ms may be written at once.
      {chunks, mark, out} = Pacing.take(out, 0)
      assert length(chunks) == 12
      assert mark == "pace:1"
      assert Pacing.held_ms(out) == 1_800
      assert {[], nil, ^out} = Pacing.take(out, 0)
      assert Pacing.next_due_ms(out, 0) == 0

      # The client confirms playback; nothing is overdue.
      out = Pacing.played(out, "pace:1", 1_200)
      refute Pacing.slow_reader?(out, 2_000)

      {chunks, _mark, out} = Pacing.take(out, 1_200)
      assert length(chunks) == 12
      # That batch is due at 2.4 s; without output.played past 12.4 s it is overdue.
      refute Pacing.slow_reader?(out, 12_300)
      assert Pacing.slow_reader?(out, 12_500)

      # The threshold is an option.
      strict = Pacing.outbound(:pcmu_8k, slow_reader_ms: 2_000) |> Pacing.push(frame)
      {_chunks, _mark, strict} = Pacing.take(strict, 0)
      refute Pacing.slow_reader?(strict, 2_100)
      assert Pacing.slow_reader?(strict, 2_200)

      cleared = Pacing.clear(out, 12_500)
      assert Pacing.held_ms(cleared) == 0
      refute Pacing.slow_reader?(cleared, 13_000)
      assert Pacing.pacing_mark?("pace:3")
      refute Pacing.pacing_mark?("router-mark")
    end

    test "a 3 s downlink stall followed by on-time confirmations is not a slow reader" do
      frame = :binary.copy(<<0>>, 800)

      paced = Pacing.outbound(:pcmu_8k, lead_ms: 500, slow_reader_ms: 8_000)
      out = Enum.reduce(1..100, paced, fn _, out -> Pacing.push(out, frame) end)

      # The socket keeps writing on schedule while the client receives nothing.
      out =
        Enum.reduce(0..3_000//100, out, fn now, out ->
          {_chunks, _mark, out} = Pacing.take(out, now)
          refute Pacing.slow_reader?(out, now)
          out
        end)

      assert %{oldest_mark: {1, 500}, pending_marks: pending} = Pacing.diagnostics(out, 3_100)
      assert pending > 1

      # The stalled bytes arrive; the client plays them and confirms each mark.
      out =
        Enum.reduce(1..out.mark_seq, out, &Pacing.played(&2, "pace:#{&1}", 3_100 + &1))

      refute Pacing.slow_reader?(out, 3_200)
      assert Pacing.diagnostics(out, 3_200).pending_marks == 0

      # Confirmations that never arrive are a slow reader after 8 s.
      {_chunks, "pace:" <> _, out} = Pacing.take(out, 3_200)
      deadline = out.deadline_ms
      refute Pacing.slow_reader?(out, deadline + 8_000)
      assert Pacing.slow_reader(out, deadline + 8_001) == :mark_overdue
    end

    test "two 3 s downlink stalls in one agent turn add up but stay under the threshold" do
      frame = :binary.copy(<<0>>, 800)

      out =
        Enum.reduce(1..300, Pacing.outbound(:pcmu_8k), fn _, out -> Pacing.push(out, frame) end)

      # Stalls start at 5 s and 12 s. The client plays at real time, so each
      # stall leaves its playback 3 s further behind the write schedule.
      lag = fn deadline ->
        cond do
          deadline <= 5_000 -> 0
          deadline <= 12_000 -> 3_000
          true -> 6_000
        end
      end

      {out, max_overdue} =
        Enum.reduce(0..20_000//100, {out, 0}, fn now, {out, max_overdue} ->
          {_chunks, _mark, out} = Pacing.take(out, now)

          out =
            out.marks
            |> :queue.to_list()
            |> Enum.filter(fn {_name, deadline} -> deadline + lag.(deadline) <= now end)
            |> Enum.reduce(out, fn {name, _deadline}, out -> Pacing.played(out, name, now) end)

          refute Pacing.slow_reader?(out, now)

          overdue =
            case Pacing.diagnostics(out, now).oldest_mark do
              {_seq, deadline} -> now - deadline
              nil -> 0
            end

          {out, max(max_overdue, overdue)}
        end)

      # Past the old 2 s threshold, within the 10 s one.
      assert max_overdue > 5_000 and max_overdue <= 6_000
      assert Pacing.diagnostics(out, 20_000).pending_marks > 0
    end

    test "a slow reader reports its cause, the oldest mark and a bounded trail" do
      frame = :binary.copy(<<0>>, 800)

      paced = Pacing.outbound(:pcmu_8k, lead_ms: 500, slow_reader_ms: 8_000)
      out = Enum.reduce(1..10, paced, fn _, out -> Pacing.push(out, frame) end)

      {_chunks, "pace:1", out} = Pacing.take(out, 0)
      out = out |> Pacing.played("pace:1", 480) |> Pacing.played("pace:9", 490)
      {_chunks, "pace:2", out} = Pacing.take(out, 500)

      assert %{
               cause: :mark_overdue,
               held_ms: 0,
               oldest_mark: {2, 1_000},
               pending_marks: 1,
               last_sent_seq: 2,
               last_played: {1, 480},
               trail: [
                 {:mark, 1, 0, 500, 500},
                 {:played, 1, 480, true},
                 {:played, 9, 490, false},
                 {:mark, 2, 500, 1_000, 500}
               ]
             } = Pacing.diagnostics(out, 9_100)

      cleared = Pacing.clear(out, 9_200)

      assert %{cause: nil, last_played: {1, 480}, trail: trail} =
               Pacing.diagnostics(cleared, 9_300)

      assert List.last(trail) == {:clear, 1, 9_200}

      # A model burst beyond the memory bound is the other cause.
      held =
        Pacing.push(Pacing.outbound(:pcmu_8k, max_held_ms: 1_000), :binary.copy(<<0>>, 8_800))

      assert Pacing.slow_reader(held, 0) == :held_limit

      # The trail keeps only the last 200 events: 8 s of 40 ms pieces.
      chatty = Enum.reduce(1..300, cleared, fn i, out -> Pacing.played(out, "pace:x", i) end)
      assert length(Pacing.diagnostics(chatty, 0).trail) == 200
    end
  end

  defp ok!(pacer, bytes, now_ms) do
    assert {:ok, pacer} = Pacing.ingest(pacer, bytes, now_ms)
    pacer
  end
end
