defmodule CommaWeb.MonoidLink.MeetingListenerTest do
  use SystemsClock.Case, async: false
  require SystemsRuntime.Proc

  alias CommaWeb.MonoidLink.MeetingListener
  alias Membrane.Opus.Encoder.Native, as: OpusEncoder

  defmodule FakeUploadTranscriber do
    def transcribe_audio_stream_with_metadata(_cfg, stream, size, filename, _prompt, opts) do
      run = fn -> opts[:transcribe_fun].(stream, size, filename) end

      case opts[:around_transcription] do
        nil -> run.()
        around -> around.(2, run)
      end
    end
  end

  defmodule BlockingAdmitTranscriber do
    def transcribe_audio_stream_with_metadata(_cfg, stream, size, filename, _prompt, opts) do
      observer = SystemsRuntime.fetch_env!(:comma_web, :mlk_listener_test_observer)
      SystemsRuntime.Proc.send(observer, {:admit_worker_ready, SystemsRuntime.Proc.self()})

      SystemsRuntime.Proc.receive do
        :proceed_admit -> :ok
      end

      run = fn -> opts[:transcribe_fun].(stream, size, filename) end

      case opts[:around_transcription] do
        nil -> run.()
        around -> around.(2, run)
      end
    end
  end

  defmodule FakeMediaBilling do
    def acquire(request) do
      observer = SystemsRuntime.fetch_env!(:comma_web, :mlk_listener_test_observer)
      SystemsRuntime.Proc.send(observer, {:billing_acquire, request})

      case SystemsRuntime.get_env(:comma_web, :mlk_listener_billing_mode, :ok) do
        :ok -> {:ok, %{observer: observer, key: request.idempotency_key}}
        {:error, reason} -> {:error, reason}
      end
    end

    def settle(job, seconds) do
      SystemsRuntime.Proc.send(job.observer, {:billing_settle, job.key, seconds})
      :ok
    end

    def fail(job) do
      SystemsRuntime.Proc.send(job.observer, {:billing_fail, job.key})
      :ok
    end
  end

  defmodule PublicResolver do
    def getaddrs(_host, _family), do: {:ok, [{93, 184, 216, 34}]}
  end

  defp wait_for_msg(match_fn, limit \\ 400)
  defp wait_for_msg(_match_fn, 0), do: flunk("expected message was not received")

  defp wait_for_msg(match_fn, remaining) do
    SystemsRuntime.Proc.receive do
      msg ->
        case match_fn.(msg) do
          {:ok, value} -> value
          :skip -> wait_for_msg(match_fn, remaining - 1)
        end
    end
  end

  defp start_task_supervisor(max_children \\ 16) do
    name = :"mlk_listener_tasks_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    {:ok, _pid} = SystemsRuntime.TaskSupervisor.start_link(name: name, max_children: max_children)
    name
  end

  setup do
    observer = SystemsRuntime.Proc.self()
    SystemsRuntime.Test.put_env(:comma_web, :mlk_listener_test_observer, observer)
    SystemsRuntime.Test.put_env(:comma_web, :mlk_listener_billing_mode, :ok)
    SystemsRuntime.Test.put_env(:salix_agent, :media_billing_mod, FakeMediaBilling)

    workspace = %{
      "id" => "ws-mlk-audio",
      "billing_account_id" => "acct-mlk-audio",
      "salix_tenant_id" => "tenant-mlk-audio",
      "default_group_id" => "group-mlk-audio",
      "router_agent_id" => "agent-mlk-audio"
    }

    {:ok, workspace: workspace, task_sup: start_task_supervisor()}
  end

  # ---- Pure protocol tests ----

  test "build_sdp_offer produces 6 recvonly BUNDLE sections without RED" do
    fp = String.duplicate("AA:", 31) <> "BB"
    offer = MeetingListener.build_sdp_offer("ufrag1234", String.duplicate("p", 24), fp, 99)
    assert String.ends_with?(offer, "\r\n")
    refute String.contains?(String.downcase(offer), "red/48000")
    assert offer =~ "a=group:BUNDLE 0 1 2 3 4 5\r\n"

    sections = String.split(offer, "\r\nm=") |> tl()
    assert length(sections) == 6
    assert Enum.at(sections, 0) =~ "audio 9 UDP/TLS/RTP/SAVPF 111"
    assert Enum.at(sections, 0) =~ "a=rtpmap:111 opus/48000/2"

    for {sec, idx} <- Enum.with_index(sections) do
      assert sec =~ "a=mid:#{idx}"
      assert sec =~ "a=recvonly"
      assert sec =~ "a=rtcp-mux"
      assert sec =~ "a=setup:active"
      assert sec =~ "a=ice-ufrag:ufrag1234"
      assert sec =~ "a=ice-pwd:#{String.duplicate("p", 24)}"
      assert sec =~ "a=fingerprint:sha-256 #{fp}"
    end

    for idx <- 1..5 do
      sec = Enum.at(sections, idx)
      assert sec =~ "video 9 UDP/TLS/RTP/SAVPF 96"
      assert sec =~ "a=rtpmap:96 H264/90000"
      assert sec =~ "a=fmtp:96 packetization-mode=1;profile-level-id=42e01f"
    end
  end

  test "parse_sdp_answer extracts passive TCP candidate, creds, fingerprint, PT, and SSRC" do
    fp = String.duplicate("12:", 31) <> "ab"

    sdp =
      Enum.join(
        [
          "v=0",
          "m=audio 40000 UDP/TLS/RTP/SAVPF 111",
          "a=mid:0",
          "a=ice-ufrag:srvufrag",
          "a=ice-pwd:server_password_0123456789",
          "a=fingerprint:sha-256 #{fp}",
          "a=rtpmap:111 opus/48000/2",
          "a=ssrc:424242 cname:slot0",
          "a=candidate:2 1 TCP 1671430143 127.0.0.1 40000 typ host tcptype passive",
          "m=video 40000 UDP/TLS/RTP/SAVPF 96",
          "a=rtpmap:96 H264/90000"
        ],
        "\r\n"
      ) <> "\r\n"

    assert {:ok, parsed} = MeetingListener.parse_sdp_answer(sdp)
    assert parsed.ip == "127.0.0.1"
    assert parsed.tcp_port == 40_000
    assert parsed.ice_ufrag == "srvufrag"
    assert parsed.ice_pwd == "server_password_0123456789"
    assert parsed.fingerprint == String.upcase(fp)
    assert parsed.audio_pt == 111
    assert parsed.audio_ssrc == 424_242

    assert {:error, :missing_tcp_candidate} =
             MeetingListener.parse_sdp_answer(
               String.replace(sdp, "tcptype passive", "tcptype active")
             )
  end

  test "STUN Binding Request/Response validates HMAC-SHA1 and CRC32 FINGERPRINT" do
    tx_id = <<1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12>>
    pwd = "remote_ice_password_123456"

    req =
      MeetingListener.build_stun_binding_request(tx_id, "r_ufrag", "l_ufrag", pwd,
        nominate?: true,
        priority: 1_853_824_767,
        tie: 42
      )

    <<0x0001::16, size::16, 0x2112A442::32, ^tx_id::binary, body::binary-size(size)>> = req
    mi_off = byte_size(body) - 32

    <<before::binary-size(^mi_off), 0x0008::16, 20::16, mac::binary-size(20), 0x8028::16, 4::16,
      crc::32>> = body

    assert Bitwise.bxor(
             :erlang.crc32(
               <<0x0001::16, mi_off + 32::16, 0x2112A442::32, tx_id::binary,
                 binary_part(body, 0, mi_off + 24)::binary>>
             ),
             0x5354554E
           ) == crc

    assert :crypto.mac(
             :hmac,
             :sha,
             pwd,
             <<0x0001::16, mi_off + 24::16, 0x2112A442::32, tx_id::binary, before::binary>>
           ) == mac

    keepalive =
      MeetingListener.build_stun_binding_request(tx_id, "r_ufrag", "l_ufrag", pwd,
        nominate?: false
      )

    assert byte_size(keepalive) < byte_size(req)

    resp = MeetingListener.build_stun_binding_response(tx_id, pwd, {127, 0, 0, 1}, 54_321)

    assert {:ok, %{ip: {127, 0, 0, 1}, port: 54_321}} =
             MeetingListener.verify_stun_binding_response(resp, tx_id, pwd)

    assert {:error, :stun_tx_mismatch} =
             MeetingListener.verify_stun_binding_response(resp, <<0::96>>, pwd)

    assert {:error, :stun_auth_failed} =
             MeetingListener.verify_stun_binding_response(
               resp,
               tx_id,
               "wrong_password_1234567890"
             )

    tampered =
      binary_part(resp, 0, byte_size(resp) - 1) <> <<Bitwise.bxor(:binary.last(resp), 0xFF)>>

    assert {:error, :stun_auth_failed} =
             MeetingListener.verify_stun_binding_response(tampered, tx_id, pwd)
  end

  test "RFC 4571 handles split chunks, coalesced frames, and zero-length keepalives" do
    {:ok, f1} = MeetingListener.rfc4571_encode("hello")
    {:ok, f2} = MeetingListener.rfc4571_encode("world!")
    combined = <<0::16>> <> f1 <> <<0::16>> <> f2

    {first_out, buf1} = MeetingListener.rfc4571_decode(<<>>, binary_part(combined, 0, 5))
    assert first_out == []

    {second_out, buf2} =
      MeetingListener.rfc4571_decode(buf1, binary_part(combined, 5, byte_size(combined) - 5))

    assert second_out == ["hello", "world!"]
    assert buf2 == <<>>

    assert {:error, :frame_too_large} =
             MeetingListener.rfc4571_encode(:binary.copy(<<0>>, 65_536))
  end

  test "downsample_48k_to_16k_mono, select_speaker_label, strip_leading_timestamp, and SSRF policy in resolve_ws_url" do
    mono48 =
      for s <- [300, 600, 900, -300, -300, -300], into: <<>>, do: <<s::signed-little-16>>

    assert MeetingListener.downsample_48k_to_16k_mono(mono48, 1) ==
             <<600::signed-little-16, -300::signed-little-16>>

    stereo48 =
      for {l, r} <- [{300, 900}, {300, 900}, {300, 900}],
          into: <<>>,
          do: <<l::signed-little-16, r::signed-little-16>>

    assert MeetingListener.downsample_48k_to_16k_mono(stereo48, 2) == <<600::signed-little-16>>

    names = %{"p1" => "Alice", "p2" => "Bob", "p-bot" => "Comma"}

    assert "Alice" ==
             MeetingListener.select_speaker_label(%{"p1" => 5, "p-bot" => 100}, names, "p-bot")

    assert "Alice" ==
             MeetingListener.select_speaker_label(%{"p1" => 10, "p2" => 1}, names, "p-bot")

    assert "Alice / Bob" ==
             MeetingListener.select_speaker_label(%{"p1" => 5, "p2" => 3}, names, "p-bot")

    assert "参会人" == MeetingListener.select_speaker_label(%{"p-bot" => 10}, names, "p-bot")
    assert "参会人" == MeetingListener.select_speaker_label(%{"unknown" => 3}, names, "p-bot")

    assert "纯正文" == MeetingListener.strip_leading_timestamp("[00:12] 纯正文")
    assert "hi" == MeetingListener.strip_leading_timestamp("[01:02:03] hi")

    # Default SSRF policy enforces wss:// and public unicast destinations.
    assert {:ok,
            %{
              scheme: :https,
              ws_scheme: :wss,
              host: "pop.example.com",
              port: 443,
              path: "/ws/meeting?ticket=abc%2B1"
            }} =
             MeetingListener.resolve_ws_url(
               %{"public_signaling_url" => "wss://pop.example.com/ws/meeting"},
               "abc+1",
               resolver: PublicResolver
             )

    assert {:ok,
            %{
              scheme: :https,
              ws_scheme: :wss,
              host: "edge.example.com",
              port: 443,
              path: "/ws/meeting?ticket=t"
            }} =
             MeetingListener.resolve_ws_url("edge.example.com", "t", resolver: PublicResolver)

    assert {:error, :invalid_pop_url} =
             MeetingListener.resolve_ws_url("ws://93.184.216.34:9000", "t")

    assert {:error, {:blocked_host, _}} =
             MeetingListener.resolve_ws_url("wss://127.0.0.1:9000", "t")

    assert {:error, {:blocked_host, _}} =
             MeetingListener.resolve_ws_url("wss://10.0.0.1:9000", "t")

    assert {:error, {:blocked_host, _}} =
             MeetingListener.resolve_ws_url("wss://169.254.169.254/ws/meeting", "t")

    assert {:error, {:blocked_host, _}} =
             MeetingListener.resolve_ws_url("wss://localhost/ws/meeting", "t")

    # Test-only allow_private_endpoints? flag permits loopback ws://.
    assert {:ok,
            %{
              scheme: :http,
              ws_scheme: :ws,
              host: "127.0.0.1",
              port: 9000,
              path: "/ws/meeting?ticket=t"
            }} =
             MeetingListener.resolve_ws_url("ws://127.0.0.1:9000", "t",
               allow_private_endpoints?: true
             )

    assert {:error, :invalid_pop_url} = MeetingListener.resolve_ws_url("ftp://bad.example", "t")

    assert {:error, :invalid_pop_url} =
             MeetingListener.resolve_ws_url("wss://user:pass@bad.example", "t")
  end

  # ---- Full loopback E2E ----

  test "loopback real Opus over SRTP/DTLS/STUN/TCP segments speech, attributes speaker, includes instance_id, strips timestamps, and settles MediaBilling",
       ctx do
    observer = SystemsRuntime.Proc.self()

    media =
      start_media_server(observer, voiced_opus_packets(30, 6_000) ++ silence_opus_packets(45))

    ws_port = start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd, [])

    {:ok, listener} =
      MeetingListener.start_link(%{
        session_pid: observer,
        call_id: "call-loopback-1",
        workspace: ctx.workspace,
        asr_task_supervisor: ctx.task_sup,
        allow_private_endpoints?: true,
        ticket: %{
          "ticket" => "tkt-loopback",
          "participant_id" => "p-bot",
          "candidate_pops" => [
            %{
              "pop_id" => "pop-local",
              "public_signaling_url" => "ws://127.0.0.1:#{ws_port}/ws/meeting"
            }
          ]
        },
        ws_ping_interval_ms: 200,
        asr_opts: [
          config_fun: fn -> {:ok, %{"provider" => "gemini", "model" => "gemini-3.8-flash"}} end,
          transcriber: FakeUploadTranscriber,
          transcribe_fun: fn stream, _size, filename ->
            wav = Enum.join(stream)
            assert String.starts_with?(wav, "RIFF")
            assert filename == "meeting-segment.wav"
            {:ok, %{transcript: "[00:01] 我们决定明天上线", duration_seconds: 2, chunks: []}}
          end
        ]
      })

    assert hello =
             wait_for_msg(fn
               {:ws_rx, %{"type" => "hello"} = m} -> {:ok, m}
               _ -> :skip
             end)

    assert hello["client_caps"]["red"] == false

    assert sub =
             wait_for_msg(fn
               {:ws_rx, %{"type" => "viewport_subscribe"} = m} -> {:ok, m}
               _ -> :skip
             end)

    assert sub["quality_cap"] == "audio_only"

    assert acquire_req =
             wait_for_msg(fn
               {:billing_acquire, r} -> {:ok, r}
               _ -> :skip
             end)

    assert acquire_req.billing_account_id == "acct-mlk-audio"
    assert acquire_req.resource_kind == "audio"
    assert acquire_req.component == "model_seconds"
    assert acquire_req.meter_unit == "second"
    assert acquire_req.idempotency_key =~ "seg:call-loopback-1:"

    assert {:settled, 2} =
             wait_for_msg(fn
               {:billing_settle, _k, s} -> {:ok, {:settled, s}}
               _ -> :skip
             end)

    assert entry =
             wait_for_msg(fn
               {:monoid_link_audio_transcript, "call-loopback-1", e} -> {:ok, e}
               _ -> :skip
             end)

    assert is_binary(entry.instance_id) and entry.instance_id != ""
    assert entry.speaker == "Alice"
    assert entry.words == "我们决定明天上线"
    assert entry.seq == 0
    assert entry.end_ms > entry.start_ms

    assert :ok = MeetingListener.drain_and_stop(listener, 3_000)
  end

  test "non-insufficient_credits billing error also halts listener immediately without transcribing",
       ctx do
    observer = SystemsRuntime.Proc.self()

    SystemsRuntime.Test.put_env(
      :comma_web,
      :mlk_listener_billing_mode,
      {:error, :account_inactive}
    )

    media =
      start_media_server(observer, voiced_opus_packets(30, 6_000) ++ silence_opus_packets(45))

    ws_port = start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd, [])
    asr_calls = :atomics.new(1, signed: false)

    {:ok, listener} =
      MeetingListener.start_link(%{
        session_pid: observer,
        call_id: "call-billing-fatal",
        workspace: ctx.workspace,
        asr_task_supervisor: ctx.task_sup,
        allow_private_endpoints?: true,
        ticket: %{
          "ticket" => "tkt-fatal",
          "participant_id" => "p-bot",
          "candidate_pops" => [
            %{
              "pop_id" => "pop-local",
              "public_signaling_url" => "ws://127.0.0.1:#{ws_port}/ws/meeting"
            }
          ]
        },
        asr_opts: [
          config_fun: fn -> {:ok, %{"provider" => "gemini", "model" => "gemini-3.8-flash"}} end,
          transcriber: FakeUploadTranscriber,
          transcribe_fun: fn _s, _sz, _fn ->
            :atomics.add(asr_calls, 1, 1)
            {:ok, %{transcript: "never", duration_seconds: 2, chunks: []}}
          end
        ]
      })

    ref = SystemsRuntime.Proc.monitor(listener)

    assert {"call-billing-fatal", :account_inactive} =
             wait_for_msg(fn
               {:monoid_link_billing_exhausted, cid, reason} -> {:ok, {cid, reason}}
               _ -> :skip
             end)

    assert :normal =
             wait_for_msg(fn
               {:DOWN, ^ref, :process, ^listener, r} -> {:ok, r}
               _ -> :skip
             end)

    assert :atomics.get(asr_calls, 1) == 0
    refute_received {:monoid_link_audio_transcript, "call-billing-fatal", _}
    refute_received {:billing_settle, _, _}
  end

  test "missing_account billing error halts listener immediately without retrying or transcribing",
       ctx do
    observer = SystemsRuntime.Proc.self()

    SystemsRuntime.Test.put_env(
      :comma_web,
      :mlk_listener_billing_mode,
      {:error, :missing_account}
    )

    media =
      start_media_server(observer, voiced_opus_packets(30, 6_000) ++ silence_opus_packets(45))

    ws_port = start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd, [])
    asr_calls = :atomics.new(1, signed: false)

    {:ok, listener} =
      MeetingListener.start_link(%{
        session_pid: observer,
        call_id: "call-missing-account",
        workspace: ctx.workspace,
        asr_task_supervisor: ctx.task_sup,
        allow_private_endpoints?: true,
        ticket: %{
          "ticket" => "tkt-missing-account",
          "participant_id" => "p-bot",
          "candidate_pops" => [
            %{
              "pop_id" => "pop-local",
              "public_signaling_url" => "ws://127.0.0.1:#{ws_port}/ws/meeting"
            }
          ]
        },
        asr_opts: [
          config_fun: fn -> {:ok, %{"provider" => "gemini", "model" => "gemini-3.8-flash"}} end,
          transcriber: FakeUploadTranscriber,
          transcribe_fun: fn _s, _sz, _fn ->
            :atomics.add(asr_calls, 1, 1)
            {:ok, %{transcript: "never", duration_seconds: 2, chunks: []}}
          end
        ]
      })

    ref = SystemsRuntime.Proc.monitor(listener)

    assert {"call-missing-account", :missing_account} =
             wait_for_msg(fn
               {:monoid_link_billing_exhausted, cid, reason} -> {:ok, {cid, reason}}
               _ -> :skip
             end)

    assert :normal =
             wait_for_msg(fn
               {:DOWN, ^ref, :process, ^listener, r} -> {:ok, r}
               _ -> :skip
             end)

    assert :atomics.get(asr_calls, 1) == 0
    refute_received {:monoid_link_audio_transcript, "call-missing-account", _}
    refute_received {:billing_settle, _, _}
  end

  test "drain timeout kills in-flight task and releases listener-owned MediaBilling hold", ctx do
    observer = SystemsRuntime.Proc.self()

    media =
      start_media_server(observer, voiced_opus_packets(30, 6_000) ++ silence_opus_packets(45))

    ws_port = start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd, [])

    {:ok, listener} =
      MeetingListener.start_link(%{
        session_pid: observer,
        call_id: "call-drain-timeout",
        workspace: ctx.workspace,
        asr_task_supervisor: ctx.task_sup,
        allow_private_endpoints?: true,
        ticket: %{
          "ticket" => "tkt-timeout",
          "participant_id" => "p-bot",
          "candidate_pops" => [
            %{
              "pop_id" => "pop-local",
              "public_signaling_url" => "ws://127.0.0.1:#{ws_port}/ws/meeting"
            }
          ]
        },
        asr_opts: [
          config_fun: fn -> {:ok, %{"provider" => "gemini", "model" => "gemini-3.8-flash"}} end,
          transcriber: FakeUploadTranscriber,
          transcribe_fun: fn _s, _sz, _fn ->
            SystemsRuntime.Proc.receive do
              :never -> {:ok, %{transcript: "late"}}
            end
          end
        ]
      })

    assert acquire_req =
             wait_for_msg(fn
               {:billing_acquire, r} -> {:ok, r}
               _ -> :skip
             end)

    assert :ok = MeetingListener.drain_and_stop(listener, 100)

    assert failed_key =
             wait_for_msg(fn
               {:billing_fail, k} -> {:ok, k}
               _ -> :skip
             end)

    assert failed_key == acquire_req.idempotency_key
    refute_received {:billing_settle, _, _}
  end

  test "transcription failure calls MediaBilling.fail and does not settle", ctx do
    observer = SystemsRuntime.Proc.self()

    media =
      start_media_server(observer, voiced_opus_packets(30, 6_000) ++ silence_opus_packets(45))

    ws_port = start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd, [])

    {:ok, listener} =
      MeetingListener.start_link(%{
        session_pid: observer,
        call_id: "call-asr-fail",
        workspace: ctx.workspace,
        asr_task_supervisor: ctx.task_sup,
        allow_private_endpoints?: true,
        ticket: %{
          "ticket" => "tkt-fail",
          "participant_id" => "p-bot",
          "candidate_pops" => [
            %{
              "pop_id" => "pop-local",
              "public_signaling_url" => "ws://127.0.0.1:#{ws_port}/ws/meeting"
            }
          ]
        },
        asr_opts: [
          config_fun: fn -> {:ok, %{"provider" => "gemini", "model" => "gemini-3.8-flash"}} end,
          transcriber: FakeUploadTranscriber,
          transcribe_fun: fn _s, _sz, _fn -> {:error, :provider_down} end
        ]
      })

    assert {:acquire, _} =
             wait_for_msg(fn
               {:billing_acquire, r} -> {:ok, {:acquire, r.idempotency_key}}
               _ -> :skip
             end)

    assert {:failed, _} =
             wait_for_msg(fn
               {:billing_fail, k} -> {:ok, {:failed, k}}
               _ -> :skip
             end)

    refute_received {:billing_settle, _, _}
    refute_received {:monoid_link_audio_transcript, "call-asr-fail", _}
    assert :ok = MeetingListener.drain_and_stop(listener, 3_000)
  end

  test "WS meeting_ended delivers trailing transcript BEFORE drained notification", ctx do
    observer = SystemsRuntime.Proc.self()

    media =
      start_media_server(observer, voiced_opus_packets(30, 6_000) ++ silence_opus_packets(35))

    ws_port =
      start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd,
        send_end_after_audio?: true
      )

    {:ok, listener} =
      MeetingListener.start_link(%{
        session_pid: observer,
        call_id: "call-ws-end",
        workspace: ctx.workspace,
        asr_task_supervisor: ctx.task_sup,
        allow_private_endpoints?: true,
        ticket: %{
          "ticket" => "tkt-end",
          "participant_id" => "p-bot",
          "candidate_pops" => [
            %{
              "pop_id" => "pop-local",
              "public_signaling_url" => "ws://127.0.0.1:#{ws_port}/ws/meeting"
            }
          ]
        },
        asr_opts: [
          config_fun: fn -> {:ok, %{"provider" => "gemini", "model" => "gemini-3.8-flash"}} end,
          transcriber: FakeUploadTranscriber,
          transcribe_fun: fn _s, _sz, _fn ->
            {:ok, %{transcript: "散会前最后一句", duration_seconds: 1, chunks: []}}
          end
        ]
      })

    ref = SystemsRuntime.Proc.monitor(listener)

    assert "meeting_ended" =
             wait_for_msg(fn
               {:monoid_link_listener_ended, "call-ws-end", r} -> {:ok, r}
               _ -> :skip
             end)

    assert entry =
             wait_for_msg(fn
               {:monoid_link_audio_transcript, "call-ws-end", e} -> {:ok, e}
               _ -> :skip
             end)

    assert entry.words == "散会前最后一句"

    assert "call-ws-end" =
             wait_for_msg(fn
               {:monoid_link_listener_drained, cid} -> {:ok, cid}
               _ -> :skip
             end)

    assert :normal =
             wait_for_msg(fn
               {:DOWN, ^ref, :process, ^listener, r} -> {:ok, r}
               _ -> :skip
             end)
  end

  test "WS kicked notifies kicked and does NOT emit meeting_ended", ctx do
    observer = SystemsRuntime.Proc.self()
    media = start_media_server(observer, [])

    ws_port =
      start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd,
        send_kicked?: true
      )

    {:ok, listener} =
      MeetingListener.start_link(%{
        session_pid: observer,
        call_id: "call-kicked",
        workspace: ctx.workspace,
        asr_task_supervisor: ctx.task_sup,
        allow_private_endpoints?: true,
        ticket: %{
          "ticket" => "tkt-kick",
          "participant_id" => "p-bot",
          "candidate_pops" => [
            %{
              "pop_id" => "pop-local",
              "public_signaling_url" => "ws://127.0.0.1:#{ws_port}/ws/meeting"
            }
          ]
        }
      })

    ref = SystemsRuntime.Proc.monitor(listener)

    assert "kicked" =
             wait_for_msg(fn
               {:monoid_link_listener_kicked, "call-kicked", r} -> {:ok, r}
               _ -> :skip
             end)

    assert :normal =
             wait_for_msg(fn
               {:DOWN, ^ref, :process, ^listener, r} -> {:ok, r}
               _ -> :skip
             end)

    refute_received {:monoid_link_listener_ended, "call-kicked", _}
    refute_received {:monoid_link_listener_drained, "call-kicked"}
  end

  test "HTTP 401 upgrade triggers ticket refresh and connects with the new ticket", ctx do
    observer = SystemsRuntime.Proc.self()
    media = start_media_server(observer, [])

    ws_port =
      start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd,
        reject_first_401?: true
      )

    {:ok, listener} =
      MeetingListener.start_link(%{
        session_pid: observer,
        call_id: "call-401",
        workspace: ctx.workspace,
        asr_task_supervisor: ctx.task_sup,
        allow_private_endpoints?: true,
        reconnect_base_ms: 15,
        ticket: %{
          "ticket" => "tkt-expired",
          "participant_id" => "p-bot",
          "candidate_pops" => [
            %{
              "pop_id" => "pop-local",
              "public_signaling_url" => "ws://127.0.0.1:#{ws_port}/ws/meeting"
            }
          ]
        }
      })

    assert ^listener =
             wait_for_msg(fn
               {:monoid_link_refresh_ticket, "call-401", pid} -> {:ok, pid}
               _ -> :skip
             end)

    SystemsRuntime.Proc.send(
      listener,
      {:monoid_link_ticket_updated, "call-401",
       {:ok,
        %{
          "call_id" => "call-401",
          "ticket" => "tkt-fresh",
          "candidate_pops" => [
            %{
              "pop_id" => "pop-local",
              "public_signaling_url" => "ws://127.0.0.1:#{ws_port}/ws/meeting"
            }
          ]
        }}}
    )

    assert hello =
             wait_for_msg(fn
               {:ws_rx, %{"type" => "hello"} = m} -> {:ok, m}
               _ -> :skip
             end)

    assert hello["ticket"] == "tkt-fresh"

    # Late ticket refresh after connection is open must be ignored (no second hello).
    SystemsRuntime.Proc.send(
      listener,
      {:monoid_link_ticket_updated, "call-401",
       {:ok,
        %{
          "call_id" => "call-401",
          "ticket" => "tkt-late-ignored",
          "candidate_pops" => [
            %{
              "pop_id" => "pop-local",
              "public_signaling_url" => "ws://127.0.0.1:#{ws_port}/ws/meeting"
            }
          ]
        }}}
    )

    SystemsClock.sleep(50)
    refute_received {:ws_rx, %{"type" => "hello", "ticket" => "tkt-late-ignored"}}
    assert :ok = MeetingListener.stop(listener)
  end

  test "repeated 401 rotates PoP and stops after bounded reconnect attempts", ctx do
    observer = SystemsRuntime.Proc.self()
    media = start_media_server(observer, [])

    pop1 =
      start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd,
        always_401?: true,
        pop_id: "pop-1",
        report_http_pop?: true
      )

    pop2 =
      start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd,
        always_401?: true,
        pop_id: "pop-2",
        report_http_pop?: true
      )

    {:ok, listener} =
      MeetingListener.start_link(%{
        session_pid: observer,
        call_id: "call-401-loop",
        workspace: ctx.workspace,
        asr_task_supervisor: ctx.task_sup,
        allow_private_endpoints?: true,
        reconnect_base_ms: 10,
        ticket: %{
          "ticket" => "tkt-bad",
          "participant_id" => "p-bot",
          "candidate_pops" => [
            %{"pop_id" => "pop-1", "public_signaling_url" => "ws://127.0.0.1:#{pop1}/ws/meeting"},
            %{"pop_id" => "pop-2", "public_signaling_url" => "ws://127.0.0.1:#{pop2}/ws/meeting"}
          ]
        }
      })

    ref = SystemsRuntime.Proc.monitor(listener)

    {refreshes, seen_pops} =
      Enum.reduce_while(1..20, {0, []}, fn _, {count, pops} ->
        SystemsRuntime.Proc.receive do
          {:http_hit, pop_id} ->
            {:cont, {count, [pop_id | pops]}}

          {:monoid_link_refresh_ticket, "call-401-loop", pid} ->
            SystemsRuntime.Proc.send(
              pid,
              {:monoid_link_ticket_updated, "call-401-loop",
               {:ok,
                %{
                  "call_id" => "call-401-loop",
                  "ticket" => "tkt-retry-#{count}",
                  "candidate_pops" => [
                    %{
                      "pop_id" => "pop-1",
                      "public_signaling_url" => "ws://127.0.0.1:#{pop1}/ws/meeting"
                    },
                    %{
                      "pop_id" => "pop-2",
                      "public_signaling_url" => "ws://127.0.0.1:#{pop2}/ws/meeting"
                    }
                  ]
                }}}
            )

            {:cont, {count + 1, pops}}

          {:DOWN, ^ref, :process, ^listener, :normal} ->
            {:halt, {count, Enum.reverse(pops)}}
        end
      end)

    assert refreshes == 5
    # Rotated away from pop-1 on retry instead of hammering the same PoP.
    assert Enum.take(seen_pops, 2) == ["pop-1", "pop-2"]
    refute Process.alive?(listener)
  end

  test "401 ticket refresh preserves pop_migrated_on_welcome? and prevents welcome ping-pong",
       ctx do
    observer = SystemsRuntime.Proc.self()
    media = start_media_server(observer, [])

    pop1 =
      start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd,
        pop_id: "pop-1",
        report_http_pop?: true,
        welcome_participants: [
          %{"pid" => "p-bot", "display_name" => "Comma", "pop_id" => "pop-1"},
          %{"pid" => "p-1", "display_name" => "Alice", "pop_id" => "pop-2"},
          %{"pid" => "p-2", "display_name" => "Bob", "pop_id" => "pop-2"}
        ]
      )

    pop2 =
      start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd,
        reject_first_401?: true,
        pop_id: "pop-2",
        report_http_pop?: true,
        welcome_participants: [
          %{"pid" => "p-bot", "display_name" => "Comma", "pop_id" => "pop-2"},
          %{"pid" => "p-1", "display_name" => "Alice", "pop_id" => "pop-1"},
          %{"pid" => "p-2", "display_name" => "Bob", "pop_id" => "pop-1"}
        ]
      )

    {:ok, listener} =
      MeetingListener.start_link(%{
        session_pid: observer,
        call_id: "call-401-migrated",
        workspace: ctx.workspace,
        asr_task_supervisor: ctx.task_sup,
        allow_private_endpoints?: true,
        reconnect_base_ms: 10,
        ticket: %{
          "ticket" => "tkt-init",
          "participant_id" => "p-bot",
          "candidate_pops" => [
            %{"pop_id" => "pop-1", "public_signaling_url" => "ws://127.0.0.1:#{pop1}/ws/meeting"},
            %{"pop_id" => "pop-2", "public_signaling_url" => "ws://127.0.0.1:#{pop2}/ws/meeting"}
          ]
        }
      })

    assert "pop-1" =
             wait_for_msg(fn
               {:http_hit, p} -> {:ok, p}
               _ -> :skip
             end)

    assert "pop-2" =
             wait_for_msg(fn
               {:http_hit, p} -> {:ok, p}
               _ -> :skip
             end)

    assert ^listener =
             wait_for_msg(fn
               {:monoid_link_refresh_ticket, "call-401-migrated", pid} -> {:ok, pid}
               _ -> :skip
             end)

    # Place pop-2 first so rotated target_idx = rem(1 + 1, 2) = 0 reconnects to pop-2
    # while pop-1 stays in candidate_pops (proving welcome does not ping-pong back).
    SystemsRuntime.Proc.send(
      listener,
      {:monoid_link_ticket_updated, "call-401-migrated",
       {:ok,
        %{
          "call_id" => "call-401-migrated",
          "ticket" => "tkt-after-401",
          "candidate_pops" => [
            %{"pop_id" => "pop-2", "public_signaling_url" => "ws://127.0.0.1:#{pop2}/ws/meeting"},
            %{"pop_id" => "pop-1", "public_signaling_url" => "ws://127.0.0.1:#{pop1}/ws/meeting"}
          ]
        }}}
    )

    assert hello =
             wait_for_msg(fn
               {:ws_rx, %{"type" => "hello", "ticket" => "tkt-after-401"} = m} -> {:ok, m}
               _ -> :skip
             end)

    assert hello["ticket"] == "tkt-after-401"
    assert SystemsRuntime.Server.get_state(listener).pop_migrated_on_welcome? == true

    SystemsClock.sleep(40)
    refute_received {:http_hit, "pop-1"}
    assert :ok = MeetingListener.stop(listener)
  end

  test "move with coalesced close frame avoids old PoP, applies backoff, and keeps new PoP alive",
       ctx do
    observer = SystemsRuntime.Proc.self()
    media = start_media_server(observer, [])

    pop2_port =
      start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd,
        pop_id: "pop-2"
      )

    pop1_port =
      start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd,
        pop_id: "pop-1",
        move_with_close_to: "ws://127.0.0.1:#{pop2_port}/ws/meeting"
      )

    {:ok, listener} =
      MeetingListener.start_link(%{
        session_pid: observer,
        call_id: "call-move",
        workspace: ctx.workspace,
        asr_task_supervisor: ctx.task_sup,
        allow_private_endpoints?: true,
        reconnect_base_ms: 15,
        ticket: %{
          "ticket" => "tkt-move",
          "participant_id" => "p-bot",
          "candidate_pops" => [
            %{
              "pop_id" => "pop-1",
              "public_signaling_url" => "ws://127.0.0.1:#{pop1_port}/ws/meeting"
            }
          ]
        }
      })

    assert sub =
             wait_for_msg(fn
               {:ws_rx, %{"type" => "viewport_subscribe"} = m} -> {:ok, m}
               _ -> :skip
             end)

    assert sub["quality_cap"] == "audio_only"
    assert Process.alive?(listener)
    assert :ok = MeetingListener.stop(listener)
  end

  test "repeated move stops after bounded reconnect attempts", ctx do
    observer = SystemsRuntime.Proc.self()
    media = start_media_server(observer, [])

    pop_a_port =
      start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd,
        pop_id: "pop-a",
        move_to_self?: true
      )

    {:ok, listener} =
      MeetingListener.start_link(%{
        session_pid: observer,
        call_id: "call-move-loop",
        workspace: ctx.workspace,
        asr_task_supervisor: ctx.task_sup,
        allow_private_endpoints?: true,
        reconnect_base_ms: 10,
        ticket: %{
          "ticket" => "tkt-move-loop",
          "participant_id" => "p-bot",
          "candidate_pops" => [
            %{
              "pop_id" => "pop-a",
              "public_signaling_url" => "ws://127.0.0.1:#{pop_a_port}/ws/meeting"
            }
          ]
        }
      })

    ref = SystemsRuntime.Proc.monitor(listener)

    assert :normal =
             wait_for_msg(fn
               {:DOWN, ^ref, :process, ^listener, r} -> {:ok, r}
               _ -> :skip
             end)
  end

  test "transient billing error skips segment without halting on first error and halts after 5 consecutive failures",
       ctx do
    observer = SystemsRuntime.Proc.self()

    SystemsRuntime.Test.put_env(
      :comma_web,
      :mlk_listener_billing_mode,
      {:error, :pricing_lookup_unavailable}
    )

    one_seg = voiced_opus_packets(25, 6_000) ++ silence_opus_packets(45)
    media = start_media_server(observer, List.flatten(List.duplicate(one_seg, 6)))
    ws_port = start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd, [])

    {:ok, listener} =
      MeetingListener.start_link(%{
        session_pid: observer,
        call_id: "call-transient-billing",
        workspace: ctx.workspace,
        asr_task_supervisor: ctx.task_sup,
        allow_private_endpoints?: true,
        ticket: %{
          "ticket" => "tkt-transient",
          "participant_id" => "p-bot",
          "candidate_pops" => [
            %{
              "pop_id" => "pop-local",
              "public_signaling_url" => "ws://127.0.0.1:#{ws_port}/ws/meeting"
            }
          ]
        },
        asr_opts: [
          config_fun: fn -> {:ok, %{"provider" => "gemini", "model" => "gemini-3.8-flash"}} end,
          transcriber: FakeUploadTranscriber,
          transcribe_fun: fn _s, _sz, _fn -> flunk("must not transcribe without hold") end
        ]
      })

    ref = SystemsRuntime.Proc.monitor(listener)

    assert {"call-transient-billing", :billing_temporarily_unavailable} =
             wait_for_msg(fn
               {:monoid_link_billing_exhausted, cid, reason} -> {:ok, {cid, reason}}
               _ -> :skip
             end)

    assert wait_for_msg(fn
             {:DOWN, ^ref, :process, ^listener, r} when r in [:normal, :noproc] -> {:ok, true}
             _ -> :skip
           end)

    refute Process.alive?(listener)
  end

  test "admit_fun worker exits cleanly when listener dies before granting admission", ctx do
    observer = SystemsRuntime.Proc.self()

    media =
      start_media_server(observer, voiced_opus_packets(30, 6_000) ++ silence_opus_packets(45))

    ws_port = start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd, [])

    {:ok, listener} =
      MeetingListener.start_link(%{
        session_pid: observer,
        call_id: "call-admit-down",
        workspace: ctx.workspace,
        asr_task_supervisor: ctx.task_sup,
        allow_private_endpoints?: true,
        ticket: %{
          "ticket" => "tkt-admit",
          "participant_id" => "p-bot",
          "candidate_pops" => [
            %{
              "pop_id" => "pop-local",
              "public_signaling_url" => "ws://127.0.0.1:#{ws_port}/ws/meeting"
            }
          ]
        },
        asr_opts: [
          config_fun: fn -> {:ok, %{"provider" => "gemini", "model" => "gemini-3.8-flash"}} end,
          transcriber: BlockingAdmitTranscriber,
          transcribe_fun: fn _s, _sz, _fn -> flunk("must not transcribe after listener dies") end
        ]
      })

    worker_pid =
      wait_for_msg(fn
        {:admit_worker_ready, pid} -> {:ok, pid}
        _ -> :skip
      end)

    wref = SystemsRuntime.Proc.monitor(worker_pid)
    :sys.suspend(listener)
    SystemsRuntime.Proc.send(worker_pid, :proceed_admit)

    # Ensure worker has entered admit_fun and enqueued {:asr_admit, ...} before listener dies.
    admit_queued? =
      Enum.reduce_while(1..100, false, fn _, _ ->
        case Process.info(listener, :messages) do
          {:messages, msgs} ->
            if Enum.any?(msgs, &match?({:asr_admit, _, ^worker_pid, _, _}, &1)) do
              {:halt, true}
            else
              SystemsClock.sleep(5)
              {:cont, false}
            end

          _ ->
            {:halt, false}
        end
      end)

    assert admit_queued?
    Process.unlink(listener)
    Process.exit(listener, :kill)

    assert wait_for_msg(fn
             {:DOWN, ^wref, :process, ^worker_pid, _reason} -> {:ok, true}
             _ -> :skip
           end)

    refute Process.alive?(listener)
    assert SystemsRuntime.TaskSupervisor.children(ctx.task_sup) == []
  end

  test "welcome switches once to the PoP with most non-self participants and alone timeout auto-ends",
       ctx do
    observer = SystemsRuntime.Proc.self()
    media = start_media_server(observer, [])

    pop2_port =
      start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd,
        pop_id: "pop-2",
        send_empty_snapshot?: true
      )

    pop1_port =
      start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd,
        pop_id: "pop-1",
        welcome_participants: [
          %{"pid" => "p-bot", "display_name" => "Comma", "pop_id" => "pop-1"},
          %{"pid" => "p-1", "display_name" => "Alice", "pop_id" => "pop-2"},
          %{"pid" => "p-2", "display_name" => "Bob", "pop_id" => "pop-2"}
        ]
      )

    {:ok, listener} =
      MeetingListener.start_link(%{
        session_pid: observer,
        call_id: "call-pop-select",
        workspace: ctx.workspace,
        asr_task_supervisor: ctx.task_sup,
        allow_private_endpoints?: true,
        alone_timeout_ms: 80,
        ticket: %{
          "ticket" => "tkt-pop",
          "participant_id" => "p-bot",
          "candidate_pops" => [
            %{
              "pop_id" => "pop-1",
              "public_signaling_url" => "ws://127.0.0.1:#{pop1_port}/ws/meeting"
            },
            %{
              "pop_id" => "pop-2",
              "public_signaling_url" => "ws://127.0.0.1:#{pop2_port}/ws/meeting"
            }
          ]
        }
      })

    ref = SystemsRuntime.Proc.monitor(listener)

    assert "alone_timeout" =
             wait_for_msg(fn
               {:monoid_link_listener_ended, "call-pop-select", r} -> {:ok, r}
               _ -> :skip
             end)

    assert "call-pop-select" =
             wait_for_msg(fn
               {:monoid_link_listener_drained, cid} -> {:ok, cid}
               _ -> :skip
             end)

    assert wait_for_msg(fn
             {:DOWN, ^ref, :process, ^listener, r} when r in [:normal, :noproc] -> {:ok, true}
             _ -> :skip
           end)

    refute Process.alive?(listener)
  end

  test "AsrTasks :max_children requeues segment and retries cleanly instead of dropping", ctx do
    observer = SystemsRuntime.Proc.self()
    tiny_sup = start_task_supervisor(1)

    {:ok, blocker} =
      SystemsRuntime.TaskSupervisor.start_child(tiny_sup, fn ->
        SystemsRuntime.Proc.receive do
          :release -> :ok
        end
      end)

    media =
      start_media_server(observer, voiced_opus_packets(30, 6_000) ++ silence_opus_packets(45))

    ws_port = start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd, [])

    {:ok, listener} =
      MeetingListener.start_link(%{
        session_pid: observer,
        call_id: "call-asr-retry",
        workspace: ctx.workspace,
        asr_task_supervisor: tiny_sup,
        allow_private_endpoints?: true,
        asr_retry_ms: 50,
        ticket: %{
          "ticket" => "tkt-retry",
          "participant_id" => "p-bot",
          "candidate_pops" => [
            %{
              "pop_id" => "pop-local",
              "public_signaling_url" => "ws://127.0.0.1:#{ws_port}/ws/meeting"
            }
          ]
        },
        asr_opts: [
          config_fun: fn -> {:ok, %{"provider" => "gemini", "model" => "gemini-3.8-flash"}} end,
          transcriber: FakeUploadTranscriber,
          transcribe_fun: fn _s, _sz, _fn ->
            {:ok, %{transcript: "重试后成功转写", duration_seconds: 2, chunks: []}}
          end
        ]
      })

    # Wait until audio arrives and the segment is queued & retried while pool is full, then free slot.
    assert :server_audio_sent =
             wait_for_msg(fn
               :server_audio_sent -> {:ok, :server_audio_sent}
               _ -> :skip
             end)

    queued? =
      Enum.reduce_while(1..100, false, fn _, _ ->
        st = SystemsRuntime.Server.get_state(listener)

        if st.transcribe_queue_len >= 1 and is_reference(st.asr_retry_timer) do
          {:halt, true}
        else
          SystemsClock.sleep(10)
          {:cont, false}
        end
      end)

    assert queued?
    SystemsRuntime.Proc.send(blocker, :release)

    assert entry =
             wait_for_msg(fn
               {:monoid_link_audio_transcript, "call-asr-retry", e} -> {:ok, e}
               _ -> :skip
             end)

    assert entry.words == "重试后成功转写"
    assert :ok = MeetingListener.drain_and_stop(listener, 3_000)
  end

  test "queue overflow beyond 16 segments drops oldest, increments dropped_chunks_count, and notifies session",
       ctx do
    observer = SystemsRuntime.Proc.self()
    tiny_sup = start_task_supervisor(1)

    {:ok, blocker} =
      SystemsRuntime.TaskSupervisor.start_child(tiny_sup, fn ->
        SystemsRuntime.Proc.receive do
          :release -> :ok
        end
      end)

    # 18 distinct voiced segments while ASR worker pool is saturated -> queue caps at 16, dropping 2 oldest.
    one_seg = voiced_opus_packets(25, 6_000) ++ silence_opus_packets(45)
    media = start_media_server(observer, List.flatten(List.duplicate(one_seg, 18)))
    ws_port = start_ws_server(observer, media.port, media.fingerprint, media.ufrag, media.pwd, [])

    {:ok, listener} =
      MeetingListener.start_link(%{
        session_pid: observer,
        call_id: "call-queue-drop",
        workspace: ctx.workspace,
        asr_task_supervisor: tiny_sup,
        allow_private_endpoints?: true,
        asr_retry_ms: 5_000,
        ticket: %{
          "ticket" => "tkt-queue-drop",
          "participant_id" => "p-bot",
          "candidate_pops" => [
            %{
              "pop_id" => "pop-local",
              "public_signaling_url" => "ws://127.0.0.1:#{ws_port}/ws/meeting"
            }
          ]
        },
        asr_opts: [
          config_fun: fn -> {:ok, %{"provider" => "gemini", "model" => "gemini-3.8-flash"}} end,
          transcriber: FakeUploadTranscriber,
          transcribe_fun: fn _s, _sz, _fn ->
            {:ok, %{transcript: "after-drop", duration_seconds: 1, chunks: []}}
          end
        ]
      })

    assert :server_audio_sent =
             wait_for_msg(fn
               :server_audio_sent -> {:ok, :server_audio_sent}
               _ -> :skip
             end)

    assert {:monoid_link_audio_transcript_dropped, "call-queue-drop", 1} =
             wait_for_msg(fn
               {:monoid_link_audio_transcript_dropped, cid, n} ->
                 {:ok, {:monoid_link_audio_transcript_dropped, cid, n}}

               _ ->
                 :skip
             end)

    st = SystemsRuntime.Server.get_state(listener)
    assert st.transcribe_queue_len == 16
    assert st.dropped_chunks_count >= 1

    SystemsRuntime.Proc.send(blocker, :release)
    assert :ok = MeetingListener.stop(listener, 3_000)
  end

  # ---- Test helpers: minimal RFC 6455 WS server & ICE-TCP/STUN/DTLS/SRTP peer ----

  defp voiced_opus_packets(count, amp) do
    enc = OpusEncoder.create(48_000, 1, 2048, 24_000, -1000)

    for i <- 0..(count - 1) do
      pcm =
        for j <- 0..959, into: <<>> do
          sample = trunc(amp * :math.sin(2.0 * :math.pi() * 440.0 * (i * 960 + j) / 48_000.0))
          <<sample::signed-little-16>>
        end

      {:ok, pkt} = OpusEncoder.encode_packet(enc, pcm, 960)
      pkt
    end
  end

  defp silence_opus_packets(count) do
    enc = OpusEncoder.create(48_000, 1, 2048, 24_000, -1000)
    zero_pcm = :binary.copy(<<0>>, 960 * 2)

    for _ <- 1..count do
      {:ok, pkt} = OpusEncoder.encode_packet(enc, zero_pcm, 960)
      pkt
    end
  end

  defp start_media_server(observer, opus_packets) do
    {pkey, cert} = ExDTLS.generate_key_cert()
    fp = cert |> ExDTLS.get_cert_fingerprint() |> MeetingListener.colon_hex_fingerprint()
    ufrag = "srvufrag1"
    pwd = "server_ice_password_123456"

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)

    spawn(fn ->
      case :gen_tcp.accept(listen, 10_000) do
        {:ok, sock} ->
          try do
            dtls =
              ExDTLS.init(
                mode: :server,
                dtls_srtp: true,
                pkey: pkey,
                cert: cert,
                verify_peer: false
              )

            serve_media_loop(sock, <<>>, dtls, nil, pwd, opus_packets, observer)
          after
            _ = :gen_tcp.close(sock)
            _ = :gen_tcp.close(listen)
          end

        {:error, _} ->
          _ = :gen_tcp.close(listen)
      end
    end)

    %{port: port, fingerprint: fp, ufrag: ufrag, pwd: pwd}
  end

  defp serve_media_loop(sock, buf, dtls, out_srtp, pwd, opus_packets, observer) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, chunk} ->
        {frames, rest} = MeetingListener.rfc4571_decode(buf, chunk)

        {next_dtls, next_srtp} =
          Enum.reduce(frames, {dtls, out_srtp}, fn frame, {d, srtp} ->
            handle_server_media_frame(sock, frame, d, srtp, pwd, opus_packets, observer)
          end)

        serve_media_loop(sock, rest, next_dtls, next_srtp, pwd, opus_packets, observer)

      {:error, _} ->
        :ok
    end
  end

  defp handle_server_media_frame(
         sock,
         <<0x0001::16, _len::16, 0x2112A442::32, tx_id::binary-size(12), _::binary>>,
         dtls,
         srtp,
         pwd,
         _opus,
         _obs
       ) do
    resp = MeetingListener.build_stun_binding_response(tx_id, pwd, {127, 0, 0, 1}, 55_555)
    {:ok, framed} = MeetingListener.rfc4571_encode(resp)
    :ok = :gen_tcp.send(sock, framed)
    {dtls, srtp}
  end

  defp handle_server_media_frame(
         sock,
         <<first, _::binary>> = data,
         dtls,
         srtp,
         _pwd,
         opus_packets,
         observer
       )
       when first in 20..63 do
    case ExDTLS.handle_data(dtls, data) do
      {:handshake_packets, packets, _timeout} ->
        for pkt <- packets do
          {:ok, framed} = MeetingListener.rfc4571_encode(pkt)
          :ok = :gen_tcp.send(sock, framed)
        end

        {dtls, srtp}

      {:handshake_finished, lkm, _rkm, profile, packets} ->
        send_server_audio_after_dtls(sock, lkm, profile, packets, opus_packets, observer, dtls)

      {:handshake_finished, lkm, _rkm, profile} ->
        send_server_audio_after_dtls(sock, lkm, profile, [], opus_packets, observer, dtls)

      _ ->
        {dtls, srtp}
    end
  end

  defp handle_server_media_frame(_sock, _frame, dtls, srtp, _pwd, _opus, _obs), do: {dtls, srtp}

  defp send_server_audio_after_dtls(sock, lkm, profile, packets, opus_packets, observer, dtls) do
    for pkt <- packets do
      {:ok, framed} = MeetingListener.rfc4571_encode(pkt)
      :ok = :gen_tcp.send(sock, framed)
    end

    {:ok, crypto} = ExLibSRTP.Policy.crypto_profile_from_dtls_srtp_protection_profile(profile)
    out_srtp = ExLibSRTP.new()

    :ok =
      ExLibSRTP.add_stream(out_srtp, %ExLibSRTP.Policy{
        ssrc: :any_outbound,
        key: lkm,
        rtp: crypto,
        rtcp: crypto
      })

    Enum.with_index(opus_packets)
    |> Enum.each(fn {opus, idx} ->
      rtp =
        %ExRTP.Packet{
          payload_type: 111,
          sequence_number: idx,
          timestamp: idx * 960,
          ssrc: 123_456,
          payload: opus
        }
        |> ExRTP.Packet.encode()

      {:ok, protected} = ExLibSRTP.protect(out_srtp, rtp)
      {:ok, framed} = MeetingListener.rfc4571_encode(protected)
      :ok = :gen_tcp.send(sock, framed)
    end)

    SystemsRuntime.Proc.send(observer, :server_audio_sent)
    {dtls, out_srtp}
  end

  defp start_ws_server(observer, media_port, media_fp, media_ufrag, media_pwd, opts) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    reject_first? = :atomics.new(1, signed: false)
    if Keyword.get(opts, :reject_first_401?, false), do: :atomics.put(reject_first?, 1, 1)

    spawn(fn ->
      accept_ws_loop(
        listen,
        observer,
        media_port,
        media_fp,
        media_ufrag,
        media_pwd,
        opts,
        reject_first?
      )
    end)

    port
  end

  defp accept_ws_loop(
         listen,
         observer,
         media_port,
         media_fp,
         media_ufrag,
         media_pwd,
         opts,
         reject_first?
       ) do
    case :gen_tcp.accept(listen, 10_000) do
      {:ok, sock} ->
        spawn(fn ->
          try do
            {:ok, req} = :gen_tcp.recv(sock, 0, 5_000)

            if Keyword.get(opts, :report_http_pop?, false) do
              SystemsRuntime.Proc.send(
                observer,
                {:http_hit, Keyword.get(opts, :pop_id, "pop-local")}
              )
            end

            if Keyword.get(opts, :always_401?, false) or
                 :atomics.compare_exchange(reject_first?, 1, 1, 0) == :ok do
              :ok =
                :gen_tcp.send(
                  sock,
                  "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                )
            else
              [_, key] = Regex.run(~r/sec-websocket-key:\s*([^\r\n]+)/i, req)

              accept =
                :crypto.hash(:sha, String.trim(key) <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
                |> Base.encode64()

              :ok =
                :gen_tcp.send(
                  sock,
                  "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: #{accept}\r\n\r\n"
                )

              answer_sdp =
                Enum.join(
                  [
                    "v=0",
                    "o=- 1 1 IN IP4 0.0.0.0",
                    "s=-",
                    "t=0 0",
                    "a=ice-lite",
                    "a=group:BUNDLE 0 1 2 3 4 5",
                    "m=audio #{media_port} UDP/TLS/RTP/SAVPF 111",
                    "c=IN IP4 127.0.0.1",
                    "a=mid:0",
                    "a=rtcp-mux",
                    "a=sendonly",
                    "a=setup:passive",
                    "a=ice-ufrag:#{media_ufrag}",
                    "a=ice-pwd:#{media_pwd}",
                    "a=fingerprint:sha-256 #{media_fp}",
                    "a=rtpmap:111 opus/48000/2",
                    "a=ssrc:123456 cname:slot0",
                    "a=candidate:2 1 TCP 1671430143 127.0.0.1 #{media_port} typ host tcptype passive"
                  ],
                  "\r\n"
                ) <> "\r\n"

              ws_server_loop(sock, <<>>, answer_sdp, observer, opts)
            end
          after
            _ = :gen_tcp.close(sock)
          end
        end)

        accept_ws_loop(
          listen,
          observer,
          media_port,
          media_fp,
          media_ufrag,
          media_pwd,
          opts,
          reject_first?
        )

      {:error, _} ->
        _ = :gen_tcp.close(listen)
    end
  end

  defp ws_server_loop(sock, buf, answer_sdp, observer, opts) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, chunk} ->
        {texts, rest} = decode_ws_client_frames(buf <> chunk, [])

        Enum.each(texts, fn raw ->
          case Jason.decode(raw) do
            {:ok, %{"type" => type} = msg} ->
              SystemsRuntime.Proc.send(observer, {:ws_rx, msg})
              handle_ws_server_msg(sock, type, msg, answer_sdp, opts)

            _ ->
              :ok
          end
        end)

        ws_server_loop(sock, rest, answer_sdp, observer, opts)

      {:error, _} ->
        :ok
    end
  end

  defp handle_ws_server_msg(sock, "hello", _msg, _answer_sdp, opts) do
    pop_id = Keyword.get(opts, :pop_id, "pop-local")

    participants =
      Keyword.get(opts, :welcome_participants, [
        %{"pid" => "p-alice", "display_name" => "Alice", "pop_id" => pop_id},
        %{"pid" => "p-bot", "display_name" => "Comma", "pop_id" => pop_id}
      ])

    send_ws_text(sock, %{
      "type" => "welcome",
      "pop_id" => pop_id,
      "meeting_id" => "m-1",
      "participant_id" => "p-bot",
      "session_epoch" => 1,
      "can_moderate" => false,
      "access_policy" => "open",
      "participants" => participants
    })

    cond do
      Keyword.get(opts, :send_kicked?, false) ->
        send_ws_text(sock, %{"type" => "kicked", "reason" => "removed"})

      target_url = Keyword.get(opts, :move_with_close_to) ->
        move_frame =
          encode_ws_text(%{
            "type" => "move",
            "reason" => "draining",
            "candidate_pops" => [
              %{"pop_id" => pop_id, "public_signaling_url" => "ws://127.0.0.1:1/ws/meeting"},
              %{"pop_id" => "pop-2", "public_signaling_url" => target_url}
            ],
            "deadline_ms" => 5_000
          })

        close_frame = <<0x88, 0x02, 1000::16>>
        :gen_tcp.send(sock, move_frame <> close_frame)

      Keyword.get(opts, :move_to_self?, false) ->
        move_frame =
          encode_ws_text(%{
            "type" => "move",
            "reason" => "draining",
            "candidate_pops" => [],
            "deadline_ms" => 5_000
          })

        close_frame = <<0x88, 0x02, 1000::16>>
        :gen_tcp.send(sock, move_frame <> close_frame)

      true ->
        :ok
    end
  end

  defp handle_ws_server_msg(sock, "sdp_offer", _msg, answer_sdp, opts) do
    pop_id = Keyword.get(opts, :pop_id, "pop-local")

    send_ws_text(sock, %{
      "type" => "room_snapshot",
      "participants" => [
        %{"pid" => "p-alice", "display_name" => "Alice", "pop_id" => pop_id},
        %{"pid" => "p-bot", "display_name" => "Comma", "pop_id" => pop_id}
      ]
    })

    send_ws_text(sock, %{
      "type" => "speaker_levels",
      "levels" => [
        %{"pid" => "p-alice", "dbov" => -16, "speaking" => true},
        %{"pid" => "p-bot", "dbov" => -5, "speaking" => true}
      ]
    })

    send_ws_text(sock, %{"type" => "sdp_answer", "sdp" => answer_sdp})
  end

  defp handle_ws_server_msg(sock, "viewport_subscribe", _msg, _answer_sdp, opts) do
    cond do
      Keyword.get(opts, :send_end_after_audio?, false) ->
        SystemsClock.sleep(150)
        send_ws_text(sock, %{"type" => "meeting_ended", "reason" => "ended_by_host"})

      Keyword.get(opts, :send_empty_snapshot?, false) ->
        send_ws_text(sock, %{
          "type" => "room_snapshot",
          "participants" => [%{"pid" => "p-bot", "display_name" => "Comma", "pop_id" => "pop-2"}]
        })

      true ->
        :ok
    end
  end

  defp handle_ws_server_msg(sock, "ping", msg, _answer_sdp, _opts) do
    send_ws_text(sock, %{
      "type" => "pong",
      "client_ms" => msg["client_ms"],
      "server_utc_ms" => SystemsClock.system_time(:millisecond)
    })
  end

  defp handle_ws_server_msg(_sock, _type, _msg, _answer_sdp, _opts), do: :ok

  defp send_ws_text(sock, map), do: :gen_tcp.send(sock, encode_ws_text(map))

  defp encode_ws_text(map) do
    payload = Jason.encode!(map)
    len = byte_size(payload)

    header =
      cond do
        len < 126 -> <<0x81, len>>
        len < 65_536 -> <<0x81, 126, len::16>>
        true -> <<0x81, 127, len::64>>
      end

    header <> payload
  end

  defp decode_ws_client_frames(<<_fin_op, masked_len, rest::binary>> = buf, acc) do
    masked? = Bitwise.band(masked_len, 0x80) != 0
    len7 = Bitwise.band(masked_len, 0x7F)

    with {len, after_len} <-
           (case {len7, rest} do
              {126, <<l::16, r::binary>>} -> {l, r}
              {127, <<l::64, r::binary>>} -> {l, r}
              {l, r} when l < 126 -> {l, r}
              _ -> :incomplete
            end),
         mask_len = if(masked?, do: 4, else: 0),
         true <- byte_size(after_len) >= mask_len + len do
      <<mask::binary-size(^mask_len), payload::binary-size(^len), tail::binary>> = after_len
      plain = if masked?, do: unmask(payload, mask), else: payload
      decode_ws_client_frames(tail, [plain | acc])
    else
      _ -> {Enum.reverse(acc), buf}
    end
  end

  defp decode_ws_client_frames(rest, acc), do: {Enum.reverse(acc), rest}

  defp unmask(payload, <<m0, m1, m2, m3>>) do
    mask = {m0, m1, m2, m3}

    for {byte, idx} <- Enum.with_index(:binary.bin_to_list(payload)), into: <<>> do
      <<Bitwise.bxor(byte, elem(mask, rem(idx, 4)))>>
    end
  end
end
