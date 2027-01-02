defmodule CommaWeb.MonoidLink.MeetingListener do
  @moduledoc """
  Direct `recvonly` `monoid.stream` audio listener for a Comma `monoid.link`
  meeting bot.

  Connects to the best PoP from `candidate_pops` via `Mint.WebSocket`
  (`/ws/meeting`, public `wss://` enforced by default via
  `SalixStore.Net.PublicHostPolicy`), negotiates a minimal audio-only
  (`red: false`, `quality_cap: "audio_only"`) WebRTC session over ICE-Lite
  passive TCP (RFC 4571, `active: :once`, `send_timeout`) + STUN + `ExDTLS` +
  `ExLibSRTP` + `ExRTP`, decodes 48 kHz Opus packets via
  `Membrane.Opus.Decoder.Native`, downsamples to 16 kHz mono s16le PCM, segments
  speech with `SalixMeetNative.ASR.Segmenter`, attributes speakers from
  `room_snapshot` + `speaker_levels` (avoiding local guesses across remote
  PoPs), and transcribes voiced segments through
  `Salix.Bindings.AgentAudioTranscriber.transcribe_upload/4`
  (`purpose: :meeting_segment`) with listener-owned `SalixAgent.MediaBilling`
  holds (`admit_media` handoff so killed/timed-out tasks never leak holds).

  On any `{:error, {:asr_billing, reason}}`, the listener trips its circuit
  breaker, releases pending holds, tears down signaling and media immediately
  without retrying or free-transcribing, and notifies the owning `Session` with
  `{:monoid_link_billing_exhausted, call_id, reason}`.
  """

  use SystemsRuntime.Server, restart: :temporary

  require Logger
  require SystemsRuntime.Proc

  alias Membrane.Opus.Decoder.Native, as: OpusDecoder
  alias Membrane.Opus.Util, as: OpusUtil
  alias Salix.Bindings.AgentAudioTranscriber
  alias SalixAgent.MediaBilling
  alias SalixMeetNative.ASR.Segmenter
  alias SalixStore.Net.PublicHostPolicy

  @magic_cookie 0x2112A442
  @fingerprint_xor 0x5354554E
  @stun_binding_request 0x0001
  @stun_binding_response 0x0101
  @stun_attr_username 0x0006
  @stun_attr_message_integrity 0x0008
  @stun_attr_xor_mapped_address 0x0020
  @stun_attr_priority 0x0024
  @stun_attr_use_candidate 0x0025
  @stun_attr_fingerprint 0x8028
  @stun_attr_ice_controlling 0x802A
  @stun_default_priority 1_853_824_767
  @stun_max_retries 3
  @stun_retry_ms 1_000
  @stun_keepalive_ms 15_000

  @ws_ping_interval_ms 500
  @ws_connect_timeout_ms 5_000
  @tcp_connect_timeout_ms 1_500
  @tcp_send_timeout_ms 2_000
  @audio_idle_flush_ms 800
  @default_drain_timeout_ms 12_000
  @handshake_timeout_ms 15_000
  @srtp_stable_ms 5_000
  @reconnect_base_ms 500
  @reconnect_max_ms 8_000
  @max_reconnect_attempts 5
  @ticket_expiry_margin_s 30
  @alone_timeout_ms 60_000
  @asr_retry_ms 500
  @max_participants 64
  @max_consecutive_billing_errors 5
  @fatal_billing_reasons [
    :insufficient_credits,
    :missing_account,
    :account_inactive,
    :missing_pricing,
    :media_billing_context_missing
  ]
  @opus_sample_rate 48_000
  @pcm_sample_rate 16_000
  @min_voiced_seconds 0.4
  @max_transcribe_concurrency 2
  @max_transcribe_queue 16
  @max_tcp_buffer_bytes 262_144
  @recent_speaker_window_ms 1_500

  @asr_task_supervisor CommaWeb.MonoidLink.AsrTasks

  @doc "Starts a supervised listener process linked to the caller."
  @spec start_link(keyword() | map()) :: {:ok, pid()} | {:error, term()}
  def start_link(opts) when is_list(opts) or is_map(opts) do
    opts_map = Map.new(opts)
    SystemsRuntime.Server.start_link(__MODULE__, opts_map)
  end

  @doc "Requests an immediate teardown of signaling, media, and pending work."
  @spec stop(pid(), timeout()) :: :ok
  def stop(pid, timeout_ms \\ 5_000) when is_pid(pid) do
    SystemsRuntime.Server.call(pid, :stop, timeout_ms)
  catch
    :exit, _ -> :ok
  end

  @doc """
  Triggers a bounded drain: closes signaling/media sockets, flushes the final
  open speech segment, waits up to `timeout_ms` for queued/in-flight billed
  transcriptions to post `{:monoid_link_audio_transcript, call_id, entry}` to
  `session_pid`, then replies `:ok` and exits `:normal`.
  """
  @spec drain_and_stop(pid(), timeout()) :: :ok
  def drain_and_stop(pid, timeout_ms \\ @default_drain_timeout_ms) when is_pid(pid) do
    SystemsRuntime.Server.call(pid, {:drain_and_stop, timeout_ms}, timeout_ms + 2_000)
  catch
    :exit, _ -> :ok
  end

  @doc "Requests an asynchronous bounded drain; posts `{:monoid_link_listener_drained, call_id}` when done."
  @spec begin_drain(pid(), pos_integer()) :: :ok
  def begin_drain(pid, timeout_ms \\ @default_drain_timeout_ms) when is_pid(pid) do
    SystemsRuntime.Proc.send(pid, {:begin_drain, timeout_ms})
    :ok
  end

  # ---- Pure protocol helpers (publicly testable) ----

  @doc """
  Builds a minimal `recvonly` SDP offer accepted by `AFK-surf/monoid-stream`
  `sdp.gleam` (`slots == 4`, 6 BUNDLE sections, NO `red/48000/2`).
  """
  @spec build_sdp_offer(String.t(), String.t(), String.t(), non_neg_integer()) :: String.t()
  def build_sdp_offer(ufrag, pwd, fingerprint, session_id \\ 1)
      when is_binary(ufrag) and is_binary(pwd) and is_binary(fingerprint) do
    norm_fp = normalize_fingerprint(fingerprint)

    header = [
      "v=0",
      "o=- #{session_id} 1 IN IP4 0.0.0.0",
      "s=-",
      "t=0 0",
      "a=group:BUNDLE 0 1 2 3 4 5",
      "a=msid-semantic: WMS *"
    ]

    audio_section = [
      "m=audio 9 UDP/TLS/RTP/SAVPF 111",
      "c=IN IP4 0.0.0.0",
      "a=mid:0",
      "a=rtcp-mux",
      "a=recvonly",
      "a=setup:active",
      "a=ice-ufrag:#{ufrag}",
      "a=ice-pwd:#{pwd}",
      "a=fingerprint:sha-256 #{norm_fp}",
      "a=rtpmap:111 opus/48000/2",
      "a=fmtp:111 minptime=10;useinbandfec=1;usedtx=1"
    ]

    video_sections =
      Enum.flat_map(1..5, fn idx ->
        [
          "m=video 9 UDP/TLS/RTP/SAVPF 96",
          "c=IN IP4 0.0.0.0",
          "a=mid:#{idx}",
          "a=rtcp-mux",
          "a=recvonly",
          "a=setup:active",
          "a=ice-ufrag:#{ufrag}",
          "a=ice-pwd:#{pwd}",
          "a=fingerprint:sha-256 #{norm_fp}",
          "a=rtpmap:96 H264/90000",
          "a=fmtp:96 packetization-mode=1;profile-level-id=42e01f"
        ]
      end)

    (header ++ audio_section ++ video_sections)
    |> Enum.join("\r\n")
    |> Kernel.<>("\r\n")
  end

  @doc """
  Parses an `sdp_answer` from `monoid.stream`, extracting passive ICE-TCP
  endpoint, ICE credentials, SHA-256 DTLS fingerprint, and audio PT/SSRC.
  """
  @spec parse_sdp_answer(String.t()) :: {:ok, map()} | {:error, term()}
  def parse_sdp_answer(sdp) when is_binary(sdp) do
    lines =
      sdp
      |> String.replace("\r\n", "\n")
      |> String.split("\n")
      |> Enum.map(&String.trim/1)

    with {:ok, ufrag} <- find_attr(lines, "a=ice-ufrag:"),
         {:ok, pwd} <- find_attr(lines, "a=ice-pwd:"),
         {:ok, fp} <- find_attr(lines, "a=fingerprint:sha-256 "),
         {:ok, {ip, tcp_port}} <- find_passive_tcp_candidate(lines),
         {:ok, {audio_pt, audio_ssrc}} <- find_audio_slot(lines) do
      {:ok,
       %{
         ip: ip,
         tcp_port: tcp_port,
         ice_ufrag: ufrag,
         ice_pwd: pwd,
         fingerprint: normalize_fingerprint(fp),
         audio_pt: audio_pt,
         audio_ssrc: audio_ssrc
       }}
    end
  end

  def parse_sdp_answer(_), do: {:error, :invalid_sdp_answer}

  @doc """
  Encodes an RFC 5389 STUN Binding Request matching `monoid-stream` `stun.gleam`.

  When `nominate?: true`, includes `PRIORITY`, `ICE-CONTROLLING`, and
  `USE-CANDIDATE`. When `nominate?: false` (consent freshness keepalive), sends
  only `USERNAME`, `MESSAGE-INTEGRITY`, and `FINGERPRINT`.
  """
  @spec build_stun_binding_request(binary(), String.t(), String.t(), String.t(), keyword()) ::
          binary()
  def build_stun_binding_request(tx_id, remote_ufrag, local_ufrag, remote_pwd, opts \\ [])
      when byte_size(tx_id) == 12 and is_binary(remote_ufrag) and is_binary(local_ufrag) and
             is_binary(remote_pwd) do
    nominate? = Keyword.get(opts, :nominate?, true)
    username = remote_ufrag <> ":" <> local_ufrag

    attrs =
      if nominate? do
        priority = Keyword.get(opts, :priority, @stun_default_priority)
        tie = Keyword.get(opts, :tie, random_uint64())

        IO.iodata_to_binary([
          stun_attr(@stun_attr_username, username),
          stun_attr(@stun_attr_priority, <<priority::32>>),
          stun_attr(@stun_attr_ice_controlling, <<tie::64>>),
          stun_attr(@stun_attr_use_candidate, <<>>)
        ])
      else
        stun_attr(@stun_attr_username, username)
      end

    sign_stun_message(@stun_binding_request, tx_id, attrs, remote_pwd)
  end

  @doc """
  Encodes an RFC 5389 STUN Binding Success Response (used by loopback tests and
  matching `stun.gleam`).
  """
  @spec build_stun_binding_response(binary(), String.t(), :inet.ip_address(), :inet.port_number()) ::
          binary()
  def build_stun_binding_response(tx_id, pwd, ip, port)
      when byte_size(tx_id) == 12 and is_binary(pwd) and is_integer(port) do
    {family, x_ip} = xor_ip_address(ip, tx_id)
    x_port = Bitwise.bxor(port, 0x2112)
    mapped = stun_attr(@stun_attr_xor_mapped_address, <<0, family, x_port::16, x_ip::binary>>)
    sign_stun_message(@stun_binding_response, tx_id, mapped, pwd)
  end

  @doc """
  Verifies an incoming STUN Binding Success Response against `expected_tx_id`
  and `remote_pwd` (checks magic cookie, transaction ID, CRC32 `FINGERPRINT`,
  and constant-time HMAC-SHA1 `MESSAGE-INTEGRITY`).
  """
  @spec verify_stun_binding_response(binary(), binary(), String.t()) ::
          {:ok, %{ip: :inet.ip_address() | nil, port: non_neg_integer() | nil}}
          | {:error, term()}
  def verify_stun_binding_response(
        <<@stun_binding_response::16, size::16, @magic_cookie::32, tx_id::binary-size(12),
          body::binary-size(size)>>,
        expected_tx_id,
        remote_pwd
      )
      when byte_size(expected_tx_id) == 12 and is_binary(remote_pwd) do
    cond do
      tx_id != expected_tx_id ->
        {:error, :stun_tx_mismatch}

      byte_size(body) < 32 ->
        {:error, :stun_truncated}

      true ->
        mi_offset = byte_size(body) - 32

        with <<before::binary-size(^mi_offset), @stun_attr_message_integrity::16, 20::16,
               mac::binary-size(20), @stun_attr_fingerprint::16, 4::16, crc::32>> <- body,
             signed = binary_part(body, 0, mi_offset + 24),
             fp_input =
               <<@stun_binding_response::16, byte_size(signed) + 8::16, @magic_cookie::32,
                 tx_id::binary, signed::binary>>,
             true <- stun_fingerprint(fp_input) == crc,
             mac_input =
               <<@stun_binding_response::16, byte_size(before) + 24::16, @magic_cookie::32,
                 tx_id::binary, before::binary>>,
             expected_mac = :crypto.mac(:hmac, :sha, remote_pwd, mac_input),
             true <- :crypto.hash_equals(mac, expected_mac) do
          {:ok, parse_xor_mapped_addr(before, tx_id)}
        else
          false -> {:error, :stun_auth_failed}
          _ -> {:error, :stun_malformed}
        end
    end
  end

  def verify_stun_binding_response(_packet, _tx_id, _pwd), do: {:error, :stun_invalid_header}

  @doc "Encodes one datagram with RFC 4571 2-byte big-endian length framing."
  @spec rfc4571_encode(binary()) :: {:ok, binary()} | {:error, :frame_too_large}
  def rfc4571_encode(datagram) when is_binary(datagram) do
    size = byte_size(datagram)

    if size <= 65_535 do
      {:ok, <<size::16, datagram::binary>>}
    else
      {:error, :frame_too_large}
    end
  end

  @doc """
  Appends `chunk` to `buffer` and decodes all complete RFC 4571 frames.
  Skips zero-length keepalives (`<<0::16>>`).
  """
  @spec rfc4571_decode(binary(), binary()) :: {[binary()], binary()}
  def rfc4571_decode(buffer, chunk) when is_binary(buffer) and is_binary(chunk) do
    decode_rfc4571_frames(buffer <> chunk, [])
  end

  defp decode_rfc4571_frames(<<0::16, rest::binary>>, acc),
    do: decode_rfc4571_frames(rest, acc)

  defp decode_rfc4571_frames(<<len::16, frame::binary-size(len), rest::binary>>, acc),
    do: decode_rfc4571_frames(rest, [frame | acc])

  defp decode_rfc4571_frames(rest, acc), do: {Enum.reverse(acc), rest}

  @doc """
  Converts 48 kHz mono or stereo s16le PCM to 16 kHz mono s16le PCM.
  Matches `SalixMeetNative.Recorder.Downmix` and `SalixMeetNative.Recorder.ASRTap`.
  """
  @spec downsample_48k_to_16k_mono(binary(), 1 | 2) :: binary()
  def downsample_48k_to_16k_mono(pcm, 2) when is_binary(pcm) do
    mono =
      for <<l::signed-little-16, r::signed-little-16 <- pcm>>,
        into: <<>>,
        do: <<div(l + r, 2)::signed-little-16>>

    downsample_48k_to_16k_mono(mono, 1)
  end

  def downsample_48k_to_16k_mono(pcm, 1) when is_binary(pcm) do
    for <<a::signed-little-16, b::signed-little-16, c::signed-little-16 <- pcm>>,
      into: <<>>,
      do: <<div(a + b + c, 3)::signed-little-16>>
  end

  @doc """
  Selects a display speaker label from per-participant active speaking counts,
  excluding `self_pid`. Returns a single name, `"A / B"` on overlap, or `"参会人"`.
  """
  @spec select_speaker_label(map(), map(), String.t() | nil) :: String.t()
  def select_speaker_label(speaker_counts, participant_names, self_pid)
      when is_map(speaker_counts) and is_map(participant_names) do
    ranked =
      speaker_counts
      |> Enum.reject(fn {pid, count} ->
        pid == self_pid or not is_number(count) or count <= 0
      end)
      |> Enum.map(fn {pid, count} ->
        name =
          participant_names
          |> Map.get(pid, "")
          |> to_string()
          |> String.trim()

        {name, count}
      end)
      |> Enum.reject(fn {name, _count} -> name == "" end)
      |> Enum.group_by(fn {name, _count} -> name end, fn {_name, count} -> count end)
      |> Enum.map(fn {name, counts} -> {name, Enum.sum(counts)} end)
      |> Enum.sort_by(fn {name, count} -> {-count, name} end)

    case ranked do
      [] ->
        "参会人"

      [{only, _}] ->
        only

      [{first, c1}, {second, c2} | _] ->
        if c2 * 3 >= c1 do
          first <> " / " <> second
        else
          first
        end
    end
  end

  @doc """
  Strips accidental leading `[MM:SS]` or `[HH:MM:SS]` timestamp prefixes from
  short meeting-segment transcripts.
  """
  @spec strip_leading_timestamp(String.t()) :: String.t()
  def strip_leading_timestamp(text) when is_binary(text) do
    text
    |> String.trim()
    |> String.replace(~r/\A\[\d{1,2}:\d{2}(?::\d{2})?\]\s*/, "")
    |> String.trim()
  end

  @doc """
  Resolves a `candidate_pops` entry and `ticket` into a WebSocket connection
  spec `{scheme, ws_scheme, host, port, path}`.

  Enforces `wss://`/`https://` and global unicast destinations via
  `SalixStore.Net.PublicHostPolicy` unless `allow_private_endpoints?: true`
  is explicitly passed (tests only).
  """
  @spec resolve_ws_url(map() | String.t(), String.t(), keyword()) ::
          {:ok,
           %{
             scheme: :http | :https,
             ws_scheme: :ws | :wss,
             host: String.t(),
             port: pos_integer(),
             path: String.t()
           }}
          | {:error, :invalid_pop_url | {:blocked_host, term()}}
  def resolve_ws_url(pop, ticket, opts \\ [])

  def resolve_ws_url(pop, ticket, opts) when is_map(pop) and is_binary(ticket) do
    raw =
      pop["public_signaling_url"] || pop[:public_signaling_url] ||
        pop["signaling_url"] || pop[:signaling_url] ||
        pop["url"] || pop[:url] ||
        pop["host"] || pop[:host]

    resolve_ws_url(raw, ticket, opts)
  end

  def resolve_ws_url(raw, ticket, opts) when is_binary(raw) and is_binary(ticket) do
    allow_private? = Keyword.get(opts, :allow_private_endpoints?, false) == true
    resolver = Keyword.get(opts, :resolver, :inet)
    trimmed = String.trim(raw)

    normalized =
      cond do
        trimmed == "" -> ""
        String.contains?(trimmed, "://") -> trimmed
        true -> "wss://" <> trimmed
      end

    uri = URI.parse(normalized)

    allowed_schemes =
      if allow_private?, do: ["wss", "ws", "https", "http"], else: ["wss", "https"]

    with true <- uri.scheme in allowed_schemes,
         true <- is_binary(uri.host) and uri.host != "",
         true <- is_nil(uri.userinfo),
         {:ok, _ips} <- validate_public_host(uri.host, allow_private?, resolver) do
      {http_scheme, ws_scheme, default_port} =
        if uri.scheme in ["wss", "https"],
          do: {:https, :wss, 443},
          else: {:http, :ws, 80}

      port = uri.port || default_port
      base_path = if uri.path in [nil, "", "/"], do: "/ws/meeting", else: uri.path
      encoded_ticket = URI.encode_www_form(ticket)

      query =
        case uri.query do
          nil -> "ticket=" <> encoded_ticket
          "" -> "ticket=" <> encoded_ticket
          q -> q <> "&ticket=" <> encoded_ticket
        end

      {:ok,
       %{
         scheme: http_scheme,
         ws_scheme: ws_scheme,
         host: uri.host,
         port: port,
         path: base_path <> "?" <> query
       }}
    else
      {:error, {:blocked_host, _}} = err -> err
      _ -> {:error, :invalid_pop_url}
    end
  end

  def resolve_ws_url(_raw, _ticket, _opts), do: {:error, :invalid_pop_url}

  defp validate_public_host(_host, true, _resolver), do: {:ok, []}

  defp validate_public_host(host, false, resolver) do
    case PublicHostPolicy.resolve_addresses(host, allow_private: false, resolver: resolver) do
      {:ok, ips} -> {:ok, ips}
      {:error, reason} -> {:error, {:blocked_host, reason}}
    end
  end

  @doc false
  def normalize_fingerprint(nil), do: nil

  def normalize_fingerprint(fp) when is_binary(fp) do
    fp |> String.trim() |> String.upcase()
  end

  @doc false
  def colon_hex_fingerprint(digest) when is_binary(digest) do
    digest
    |> Base.encode16(case: :upper)
    |> :binary.bin_to_list()
    |> Enum.chunk_every(2)
    |> Enum.map_join(":", &List.to_string/1)
  end

  # ---- Server callbacks ----

  @impl true
  def init(opts) do
    SystemsRuntime.Proc.trap_exit(true)

    session_pid = Map.fetch!(opts, :session_pid)
    call_id = Map.fetch!(opts, :call_id)
    workspace = Map.fetch!(opts, :workspace)
    ticket_map = Map.fetch!(opts, :ticket)

    ticket = ticket_map["ticket"] || ticket_map[:ticket]
    pops = List.wrap(ticket_map["candidate_pops"] || ticket_map[:candidate_pops])
    self_pid = ticket_map["participant_id"] || ticket_map[:participant_id]
    instance_id = Map.get(opts, :instance_id) || random_token(8)
    instance_seq = Map.get(opts, :instance_seq, 0)
    time_offset_ms = max(Map.get(opts, :time_offset_ms, 0), 0)
    session_mon_ref = SystemsRuntime.Proc.monitor(session_pid)

    state = %{
      session_pid: session_pid,
      session_mon_ref: session_mon_ref,
      call_id: call_id,
      instance_id: instance_id,
      instance_seq: instance_seq,
      time_offset_ms: time_offset_ms,
      workspace: workspace,
      ticket: ticket,
      exp_utc_s: ticket_map["exp_utc_s"] || ticket_map[:exp_utc_s],
      candidate_pops: pops,
      pop_index: 0,
      pending_pop_index: nil,
      last_auth_failed_pop_index: nil,
      current_pop_id: nil,
      pop_migrated_on_welcome?: false,
      self_pid: self_pid,
      participant_names: %{},
      participant_pops: %{},
      saw_other_participant?: false,
      alone_timer: nil,
      recent_speakers: %{},
      asr_task_supervisor:
        Map.get(opts, :asr_task_supervisor) ||
          Map.get(opts, :task_supervisor, @asr_task_supervisor),
      asr_opts: Map.get(opts, :asr_opts, []),
      ws_connect_opts: Map.get(opts, :ws_connect_opts, []),
      dtls_opts: Map.get(opts, :dtls_opts, []),
      allow_private_endpoints?: Map.get(opts, :allow_private_endpoints?, false) == true,
      host_resolver: Map.get(opts, :host_resolver, :inet),
      drain_timeout_ms: Map.get(opts, :drain_timeout_ms, @default_drain_timeout_ms),
      ws_ping_interval_ms: Map.get(opts, :ws_ping_interval_ms, @ws_ping_interval_ms),
      handshake_timeout_ms: Map.get(opts, :handshake_timeout_ms, @handshake_timeout_ms),
      srtp_stable_ms: Map.get(opts, :srtp_stable_ms, @srtp_stable_ms),
      reconnect_base_ms: Map.get(opts, :reconnect_base_ms, @reconnect_base_ms),
      alone_timeout_ms: Map.get(opts, :alone_timeout_ms, @alone_timeout_ms),
      asr_retry_ms: Map.get(opts, :asr_retry_ms, @asr_retry_ms),
      min_voiced_seconds: Map.get(opts, :min_voiced_seconds, @min_voiced_seconds),
      # Signaling state
      ws_conn: nil,
      ws_ref: nil,
      ws: nil,
      ws_phase: :connecting,
      ws_status: nil,
      ws_headers: nil,
      ws_buffered_data: [],
      ws_ping_timer: nil,
      handshake_timer: nil,
      srtp_stable_timer: nil,
      reconnect_timer: nil,
      reconnect_attempts: 0,
      awaiting_ticket?: false,
      ticket_wait_timer: nil,
      # Media transport state
      media_phase: :idle,
      tcp_socket: nil,
      tcp_buffer: <<>>,
      remote_sdp: nil,
      local_ufrag: nil,
      local_pwd: nil,
      local_pkey: nil,
      local_cert: nil,
      local_fingerprint: nil,
      stun_tx_id: nil,
      stun_attempts: 0,
      stun_retry_timer: nil,
      stun_keepalive_timer: nil,
      dtls: nil,
      dtls_timer: nil,
      in_srtp: nil,
      # Opus + VAD + Speaker attribution
      opus_decoder: nil,
      opus_channels: nil,
      rtp_cursor_sample: 0,
      last_rtp_ts: nil,
      segmenter: %Segmenter{},
      idle_flush_timer: nil,
      idle_flush_token: nil,
      current_seg: nil,
      seg_seq: 0,
      # Bounded billing transcription queue
      transcribe_queue: :queue.new(),
      transcribe_queue_len: 0,
      dropped_chunks_count: 0,
      in_flight_tasks: %{},
      asr_retry_timer: nil,
      # Lifecycle / circuit breaker
      consecutive_billing_errors: 0,
      billing_exhausted?: false,
      stopping?: false,
      draining?: false,
      drain_waiter: nil,
      drain_timer: nil,
      drain_notify?: false,
      ended_reason: nil
    }

    {:ok, state, {:continue, :connect_next_pop}}
  end

  @impl true
  def handle_continue(:connect_next_pop, state) do
    case connect_ws(state) do
      {:ok, next_state} ->
        {:noreply, next_state}

      {:error, reason} ->
        Logger.warning("monoid_link_listener_connect_failed reason=#{safe_reason(reason)}")
        {:noreply, schedule_reconnect(state, reason)}
    end
  end

  @impl true
  def handle_call(:stop, _from, state) do
    state = cleanup_all(%{state | stopping?: true})
    {:stop, :normal, :ok, state}
  end

  def handle_call({:drain_and_stop, timeout_ms}, from, state) do
    if state.billing_exhausted? do
      {:stop, :normal, :ok, cleanup_all(%{state | stopping?: true})}
    else
      state = start_drain(%{state | drain_waiter: from}, timeout_ms, false)
      maybe_finish_drain(state)
    end
  end

  @impl true
  def handle_info({:begin_drain, timeout_ms}, state) do
    cond do
      state.stopping? or state.billing_exhausted? ->
        SystemsRuntime.Proc.send(
          state.session_pid,
          {:monoid_link_listener_drained, state.call_id}
        )

        {:stop, :normal, cleanup_all(%{state | stopping?: true})}

      state.draining? ->
        {:noreply, state}

      true ->
        state = start_drain(state, timeout_ms, true)
        maybe_finish_drain(state)
    end
  end

  def handle_info({:monoid_link_ticket_updated, call_id, result}, %{call_id: call_id} = state) do
    cond do
      not state.awaiting_ticket? ->
        # Ignore late ticket refreshes when already connected or not awaiting one.
        {:noreply, state}

      state.stopping? or state.draining? or state.billing_exhausted? ->
        if state.ticket_wait_timer, do: _ = SystemsClock.cancel_timer(state.ticket_wait_timer)
        {:noreply, %{state | awaiting_ticket?: false, ticket_wait_timer: nil}}

      true ->
        if state.ticket_wait_timer, do: _ = SystemsClock.cancel_timer(state.ticket_wait_timer)
        if state.reconnect_timer, do: _ = SystemsClock.cancel_timer(state.reconnect_timer)

        state = %{
          state
          | awaiting_ticket?: false,
            ticket_wait_timer: nil,
            reconnect_timer: nil
        }

        handle_refreshed_ticket(state, call_id, result)
    end
  end

  def handle_info({:monoid_link_ticket_updated, _stale_call_id, _result}, state),
    do: {:noreply, state}

  def handle_info(:ticket_refresh_timeout, %{awaiting_ticket?: true} = state) do
    state = %{state | awaiting_ticket?: false, ticket_wait_timer: nil}
    schedule_reconnect_or_stop(state, :ticket_refresh_timeout)
  end

  def handle_info(:ticket_refresh_timeout, state),
    do: {:noreply, %{state | ticket_wait_timer: nil}}

  def handle_info(
        :reconnect_pop,
        %{stopping?: false, draining?: false, billing_exhausted?: false} = state
      ) do
    state = %{state | reconnect_timer: nil}

    if ticket_expiring_soon?(state.exp_utc_s) do
      request_ticket_refresh_or_stop(state)
    else
      total = max(length(state.candidate_pops), 1)

      next_idx =
        case state.pending_pop_index do
          idx when is_integer(idx) and idx >= 0 -> rem(idx, total)
          _ -> rem(state.pop_index + 1, total)
        end

      next_state = %{state | pop_index: next_idx, pending_pop_index: nil}

      case connect_ws(next_state) do
        {:ok, connected} -> {:noreply, connected}
        {:error, reason} -> schedule_reconnect_or_stop(next_state, reason)
      end
    end
  end

  def handle_info(:reconnect_pop, state), do: {:noreply, %{state | reconnect_timer: nil}}

  def handle_info(
        :handshake_timeout,
        %{stopping?: false, draining?: false, media_phase: phase} = state
      )
      when phase != :srtp_ready do
    state = %{state | handshake_timer: nil}
    Logger.warning("monoid_link_listener_handshake_timeout phase=#{phase}")
    state = state |> flush_segmenter() |> close_ws_and_media()
    schedule_reconnect_or_stop(state, :handshake_timeout)
  end

  def handle_info(:handshake_timeout, state), do: {:noreply, %{state | handshake_timer: nil}}

  def handle_info(:srtp_stable, %{media_phase: :srtp_ready} = state) do
    SystemsRuntime.Proc.send(
      state.session_pid,
      {:monoid_link_listener_stable, state.call_id}
    )

    {:noreply,
     %{
       state
       | srtp_stable_timer: nil,
         reconnect_attempts: 0,
         last_auth_failed_pop_index: nil
     }}
  end

  def handle_info(:srtp_stable, state), do: {:noreply, %{state | srtp_stable_timer: nil}}

  def handle_info(
        :alone_timeout,
        %{stopping?: false, draining?: false, billing_exhausted?: false} = state
      ) do
    state = %{state | alone_timer: nil, ended_reason: "alone_timeout"}

    SystemsRuntime.Proc.send(
      state.session_pid,
      {:monoid_link_listener_ended, state.call_id, "alone_timeout"}
    )

    state = start_drain(state, state.drain_timeout_ms, true)
    maybe_finish_drain(state)
  end

  def handle_info(:alone_timeout, state), do: {:noreply, %{state | alone_timer: nil}}

  def handle_info(:asr_retry, %{stopping?: false, billing_exhausted?: false} = state) do
    state = maybe_dispatch_transcriptions(%{state | asr_retry_timer: nil})
    if state.draining?, do: maybe_finish_drain(state), else: {:noreply, state}
  end

  def handle_info(:asr_retry, state), do: {:noreply, %{state | asr_retry_timer: nil}}

  def handle_info(:ws_ping, %{stopping?: false, draining?: false, ws: %Mint.WebSocket{}} = state) do
    state = %{state | ws_ping_timer: nil}
    now_ms = SystemsClock.system_time(:millisecond)

    case send_ws_json(state, %{"type" => "ping", "client_ms" => now_ms}) do
      {:ok, next_state} ->
        {:noreply, arm_ws_ping(next_state)}

      {:error, next_state} ->
        handle_ws_disconnect(next_state, :ping_failed)
    end
  end

  def handle_info(:ws_ping, state), do: {:noreply, %{state | ws_ping_timer: nil}}

  def handle_info(:stun_retry, %{media_phase: :stun_connecting, stopping?: false} = state) do
    state = %{state | stun_retry_timer: nil}

    if state.stun_attempts >= @stun_max_retries do
      Logger.warning("monoid_link_listener_stun_timeout")
      handle_ws_disconnect(state, :stun_timeout)
    else
      {:noreply, send_stun_request(state, true)}
    end
  end

  def handle_info(:stun_retry, state), do: {:noreply, %{state | stun_retry_timer: nil}}

  def handle_info(:stun_keepalive, %{media_phase: :srtp_ready, stopping?: false} = state) do
    state = %{state | stun_keepalive_timer: nil}
    state = send_stun_request(state, false)
    {:noreply, arm_stun_keepalive(state)}
  end

  def handle_info(:stun_keepalive, state), do: {:noreply, %{state | stun_keepalive_timer: nil}}

  def handle_info(:dtls_timeout, %{dtls: nil} = state), do: {:noreply, state}

  def handle_info(:dtls_timeout, %{stopping?: false} = state) do
    state = %{state | dtls_timer: nil}

    case ExDTLS.handle_timeout(state.dtls) do
      {:retransmit, packets, timeout} ->
        state = send_tcp_frames(state, packets)
        {:noreply, arm_dtls_timer(state, timeout)}

      :ok ->
        {:noreply, state}
    end
  end

  def handle_info(:dtls_timeout, state), do: {:noreply, %{state | dtls_timer: nil}}

  def handle_info(
        {:audio_idle_flush, token},
        %{idle_flush_token: token, stopping?: false} = state
      ) do
    {:noreply, flush_segmenter(%{state | idle_flush_timer: nil, idle_flush_token: nil})}
  end

  def handle_info({:audio_idle_flush, _stale}, state), do: {:noreply, state}

  def handle_info(:drain_timeout, %{draining?: true} = state) do
    state = %{state | drain_timer: nil}
    state = release_and_kill_in_flight_tasks(state)

    state = %{
      state
      | in_flight_tasks: %{},
        transcribe_queue: :queue.new(),
        transcribe_queue_len: 0
    }

    finish_drain(state)
  end

  def handle_info(:drain_timeout, state), do: {:noreply, %{state | drain_timer: nil}}

  # ---- Listener-owned MediaBilling hold admission & task results ----

  def handle_info({:asr_admit, task_ref, worker_pid, seconds, acquire}, state) do
    case Map.get(state.in_flight_tasks, task_ref) do
      %{pid: ^worker_pid} = info ->
        if state.stopping? or state.billing_exhausted? do
          SystemsRuntime.Proc.exit(worker_pid, :kill)
          {:noreply, state}
        else
          case safe_acquire(acquire) do
            {:ok, %{idempotent: true}} ->
              kill_task_entry(info)
              state = %{state | in_flight_tasks: Map.delete(state.in_flight_tasks, task_ref)}

              handle_transcribe_result(
                state,
                info.meta,
                {:error, {:asr_billing, :already_started}}
              )

            {:ok, job} ->
              updated = Map.merge(info, %{held_job: job, held_seconds: seconds})
              SystemsRuntime.Proc.send(worker_pid, {:asr_admitted, task_ref})

              {:noreply,
               %{state | in_flight_tasks: Map.put(state.in_flight_tasks, task_ref, updated)}}

            {:error, reason} ->
              kill_task_entry(info)
              state = %{state | in_flight_tasks: Map.delete(state.in_flight_tasks, task_ref)}
              handle_transcribe_result(state, info.meta, {:error, {:asr_billing, reason}})
          end
        end

      _ ->
        SystemsRuntime.Proc.exit(worker_pid, :kill)
        {:noreply, state}
    end
  end

  def handle_info({:transcribe_done, task_ref, meta, result}, state) do
    case Map.pop(state.in_flight_tasks, task_ref) do
      {nil, _} ->
        {:noreply, state}

      {info, rest} ->
        if is_reference(info.mon_ref), do: SystemsRuntime.Proc.demonitor(info.mon_ref, [:flush])
        state = %{state | in_flight_tasks: rest}
        settled_result = settle_held_job(info, result)
        handle_transcribe_result(state, meta, settled_result)
    end
  end

  def handle_info({:DOWN, mon_ref, :process, _pid, _reason}, %{session_mon_ref: mon_ref} = state) do
    {:stop, :normal, cleanup_all(%{state | stopping?: true, session_mon_ref: nil})}
  end

  def handle_info({:DOWN, mon_ref, :process, _pid, reason}, state) do
    case Enum.find(state.in_flight_tasks, fn {_ref, info} -> info.mon_ref == mon_ref end) do
      {task_ref, info} ->
        Logger.warning("monoid_link_listener_asr_task_down reason=#{safe_reason(reason)}")
        maybe_fail_held_job(info)
        state = %{state | in_flight_tasks: Map.delete(state.in_flight_tasks, task_ref)}
        state = maybe_dispatch_transcriptions(state)
        if state.draining?, do: maybe_finish_drain(state), else: {:noreply, state}

      nil ->
        {:noreply, state}
    end
  end

  # ---- TCP media socket messages (active: :once backpressure) ----

  def handle_info(
        {:tcp, sock, chunk},
        %{tcp_socket: sock, stopping?: false, draining?: false} = state
      ) do
    {frames, rest} = rfc4571_decode(state.tcp_buffer, chunk)

    if byte_size(rest) > @max_tcp_buffer_bytes do
      Logger.warning("monoid_link_listener_tcp_buffer_overflow")
      handle_ws_disconnect(%{state | tcp_buffer: <<>>}, :tcp_overflow)
    else
      state = %{state | tcp_buffer: rest}

      case Enum.reduce_while(frames, {:ok, state}, fn frame, {:ok, acc} ->
             case handle_media_datagram(acc, frame) do
               {:ok, next} -> {:cont, {:ok, next}}
               {:error, reason, next} -> {:halt, {:error, reason, next}}
             end
           end) do
        {:ok, next_state} ->
          if next_state.tcp_socket == sock and not next_state.stopping? and
               not next_state.draining? do
            _ = :inet.setopts(sock, active: :once)
          end

          {:noreply, next_state}

        {:error, reason, next_state} ->
          Logger.warning("monoid_link_listener_media_error reason=#{safe_reason(reason)}")
          handle_ws_disconnect(next_state, reason)
      end
    end
  end

  def handle_info({:tcp_closed, sock}, %{tcp_socket: sock} = state) do
    if state.stopping? or state.draining? or state.billing_exhausted? do
      {:noreply, %{state | tcp_socket: nil}}
    else
      handle_ws_disconnect(%{state | tcp_socket: nil}, :tcp_closed)
    end
  end

  def handle_info({:tcp_error, sock, reason}, %{tcp_socket: sock} = state) do
    if state.stopping? or state.draining? or state.billing_exhausted? do
      {:noreply, %{state | tcp_socket: nil}}
    else
      handle_ws_disconnect(%{state | tcp_socket: nil}, {:tcp_error, reason})
    end
  end

  # ---- Mint.WebSocket messages ----

  def handle_info(message, %{ws_conn: conn, stopping?: false, draining?: false} = state)
      when not is_nil(conn) do
    case Mint.WebSocket.stream(conn, message) do
      {:ok, conn, responses} ->
        handle_ws_responses(%{state | ws_conn: conn}, responses)

      {:error, conn, reason, responses} ->
        state = %{state | ws_conn: conn}

        case handle_ws_responses(state, responses) do
          {:noreply, next_state} -> handle_ws_disconnect(next_state, reason)
          stop -> stop
        end

      :unknown ->
        {:noreply, state}
    end
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _ = cleanup_all(state)
    :ok
  end

  # ---- Signaling (Mint.WebSocket) ----

  defp connect_ws(%{candidate_pops: []} = _state), do: {:error, :no_candidate_pops}

  defp connect_ws(state) do
    total = length(state.candidate_pops)
    start_idx = rem(state.pop_index, total)
    try_connect_pops(state, start_idx, total, :no_candidate_pops)
  end

  defp try_connect_pops(_state, _idx, 0, last_err), do: {:error, last_err}

  defp try_connect_pops(state, idx, remaining, _last_err) do
    pop = Enum.at(state.candidate_pops, idx)
    pop_id = pop_id_of(pop)

    case resolve_ws_url(pop, state.ticket,
           allow_private_endpoints?: state.allow_private_endpoints?,
           resolver: state.host_resolver
         ) do
      {:ok, url} ->
        connect_opts =
          Keyword.merge(
            [protocols: [:http1], transport_opts: [timeout: @ws_connect_timeout_ms]],
            state.ws_connect_opts
          )

        case Mint.HTTP.connect(url.scheme, url.host, url.port, connect_opts) do
          {:ok, conn} ->
            case Mint.WebSocket.upgrade(url.ws_scheme, conn, url.path, []) do
              {:ok, conn, ref} ->
                {:ok,
                 %{
                   state
                   | pop_index: idx,
                     current_pop_id: pop_id,
                     ws_conn: conn,
                     ws_ref: ref,
                     ws: nil,
                     ws_phase: :upgrading,
                     ws_status: nil,
                     ws_headers: nil,
                     ws_buffered_data: []
                 }
                 |> arm_handshake_timer()}

              {:error, conn, reason} ->
                _ = safe_close_mint(conn)

                try_connect_pops(
                  state,
                  rem(idx + 1, length(state.candidate_pops)),
                  remaining - 1,
                  reason
                )
            end

          {:error, reason} ->
            try_connect_pops(
              state,
              rem(idx + 1, length(state.candidate_pops)),
              remaining - 1,
              reason
            )
        end

      {:error, reason} ->
        try_connect_pops(state, rem(idx + 1, length(state.candidate_pops)), remaining - 1, reason)
    end
  end

  defp handle_ws_responses(state, responses) do
    Enum.reduce_while(responses, {:noreply, state}, fn response, {:noreply, acc} ->
      case handle_ws_response(acc, response) do
        {:noreply, next} -> {:cont, {:noreply, next}}
        {:halt_ws, next} -> {:halt, {:noreply, next}}
        {:stop, reason, next} -> {:halt, {:stop, reason, next}}
      end
    end)
  end

  defp handle_ws_response(%{ws_ref: ref} = state, {:status, ref, status}) do
    {:noreply, %{state | ws_status: status}}
  end

  defp handle_ws_response(%{ws_ref: ref} = state, {:headers, ref, headers}) do
    {:noreply, %{state | ws_headers: headers}}
  end

  defp handle_ws_response(%{ws_ref: ref, ws: nil} = state, {:data, ref, data}) do
    {:noreply, %{state | ws_buffered_data: state.ws_buffered_data ++ [data]}}
  end

  defp handle_ws_response(%{ws_ref: ref, ws: nil} = state, {:done, ref}) do
    case Mint.WebSocket.new(state.ws_conn, ref, state.ws_status, state.ws_headers || []) do
      {:ok, conn, ws} ->
        buffered = state.ws_buffered_data

        state = %{
          state
          | ws_conn: conn,
            ws: ws,
            ws_phase: :open,
            ws_buffered_data: []
        }

        hello = %{
          "type" => "hello",
          "ticket" => state.ticket,
          "client_caps" => %{"red" => false, "h264" => true, "max_video_slots" => 4},
          "device_state" => %{"audio_muted" => true, "video_muted" => true},
          "last_chat_hlc" => nil
        }

        case send_ws_json(state, hello) do
          {:ok, next_state} ->
            Enum.reduce_while(buffered, {:noreply, next_state}, fn chunk, {:noreply, acc} ->
              case decode_ws_chunk(acc, chunk) do
                {:noreply, n} -> {:cont, {:noreply, n}}
                {:halt_ws, n} -> {:halt, {:halt_ws, n}}
                stop -> {:halt, stop}
              end
            end)

          {:error, next_state} ->
            handle_ws_disconnect(next_state, :hello_send_failed)
        end

      {:error, conn, reason} ->
        status = upgrade_failure_status(reason, state.ws_status)
        _ = safe_close_mint(conn)
        cleaned = %{state | ws_conn: nil, ws_ref: nil, ws: nil, ws_buffered_data: []}

        if status in [401, 403] do
          cleaned = %{cleaned | last_auth_failed_pop_index: cleaned.pop_index}

          case request_ticket_refresh_or_stop(close_ws_and_media(cleaned)) do
            {:noreply, next} -> {:halt_ws, next}
            stop -> stop
          end
        else
          case handle_ws_disconnect(cleaned, reason) do
            {:noreply, next} -> {:halt_ws, next}
            stop -> stop
          end
        end
    end
  end

  defp handle_ws_response(%{ws_ref: ref, ws: %Mint.WebSocket{}} = state, {:data, ref, data}) do
    decode_ws_chunk(state, data)
  end

  defp handle_ws_response(state, _other), do: {:noreply, state}

  defp decode_ws_chunk(state, data) do
    case Mint.WebSocket.decode(state.ws, data) do
      {:ok, ws, frames} ->
        state = %{state | ws: ws}

        Enum.reduce_while(frames, {:noreply, state}, fn frame, {:noreply, acc} ->
          case handle_ws_frame(acc, frame) do
            {:noreply, next} -> {:cont, {:noreply, next}}
            {:halt_ws, next} -> {:halt, {:halt_ws, next}}
            stop -> {:halt, stop}
          end
        end)

      {:error, ws, reason} ->
        case handle_ws_disconnect(%{state | ws: ws}, {:ws_decode, reason}) do
          {:noreply, next} -> {:halt_ws, next}
          stop -> stop
        end
    end
  end

  defp handle_ws_frame(state, {:text, raw}) do
    case Jason.decode(raw) do
      {:ok, msg} when is_map(msg) -> handle_signal_event(state, msg)
      _ -> {:noreply, state}
    end
  end

  defp handle_ws_frame(state, {:ping, payload}) do
    case send_ws_frame(state, {:pong, payload}) do
      {:ok, next_state} -> {:noreply, next_state}
      {:error, next_state} -> handle_ws_disconnect(next_state, :pong_send_failed)
    end
  end

  defp handle_ws_frame(state, {:close, _code, _reason}) do
    case handle_ws_disconnect(state, :ws_closed) do
      {:noreply, next} -> {:halt_ws, next}
      stop -> stop
    end
  end

  defp handle_ws_frame(state, _frame), do: {:noreply, state}

  defp handle_signal_event(state, %{"type" => "welcome"} = msg) do
    participant_id = msg["participant_id"] || state.self_pid
    current_pop_id = msg["pop_id"] || state.current_pop_id
    {names, pops} = replace_participants(msg["participants"])

    state =
      %{
        state
        | self_pid: participant_id,
          current_pop_id: current_pop_id,
          participant_names: names,
          participant_pops: pops
      }
      |> update_alone_timer()

    case maybe_best_pop_index(state) do
      {:switch, target_idx} ->
        next_state =
          state
          |> flush_segmenter()
          |> close_ws_and_media()
          |> Map.merge(%{pop_index: target_idx, pop_migrated_on_welcome?: true})

        case connect_ws(next_state) do
          {:ok, connected} ->
            {:halt_ws, connected}

          {:error, reason} ->
            case schedule_reconnect_or_stop(next_state, reason) do
              {:noreply, n} -> {:halt_ws, n}
              stop -> stop
            end
        end

      :keep ->
        {pkey, cert} = ExDTLS.generate_key_cert()
        fp = cert |> ExDTLS.get_cert_fingerprint() |> colon_hex_fingerprint()
        ufrag = random_token(8)
        pwd = random_token(24)
        offer = build_sdp_offer(ufrag, pwd, fp, SystemsClock.system_time(:millisecond))

        state =
          %{
            state
            | local_pkey: pkey,
              local_cert: cert,
              local_fingerprint: fp,
              local_ufrag: ufrag,
              local_pwd: pwd
          }
          |> arm_ws_ping()

        case send_ws_json(state, %{"type" => "sdp_offer", "sdp" => offer}) do
          {:ok, next_state} -> {:noreply, next_state}
          {:error, next_state} -> handle_ws_disconnect(next_state, :sdp_offer_failed)
        end
    end
  end

  defp handle_signal_event(state, %{"type" => "sdp_answer", "sdp" => sdp})
       when is_binary(sdp) do
    subscribe = %{
      "type" => "viewport_subscribe",
      "sub_version" => 1,
      "pinned_pid" => nil,
      "visible_pids" => [],
      "screen_share_active" => false,
      "quality_cap" => "audio_only"
    }

    with {:ok, state} <- send_ws_json(state, subscribe),
         {:ok, answer} <- parse_sdp_answer(sdp),
         {:ok, state} <- connect_media_tcp(state, answer) do
      {:noreply, send_stun_request(state, true)}
    else
      {:error, %{} = next_state} ->
        handle_ws_disconnect(next_state, :subscribe_failed)

      {:error, reason} ->
        Logger.warning("monoid_link_listener_answer_failed reason=#{safe_reason(reason)}")
        handle_ws_disconnect(state, reason)
    end
  end

  defp handle_signal_event(state, %{"type" => "room_snapshot"} = msg) do
    {names, pops} = replace_participants(msg["participants"])

    state =
      %{state | participant_names: names, participant_pops: pops}
      |> update_alone_timer()

    {:noreply, state}
  end

  defp handle_signal_event(state, %{"type" => "speaker_levels", "levels" => levels})
       when is_list(levels) do
    now_ms = SystemsClock.monotonic_time(:millisecond)

    active_pids =
      levels
      |> Enum.filter(fn
        %{"pid" => pid, "speaking" => true} when is_binary(pid) -> pid != state.self_pid
        _ -> false
      end)
      |> Enum.map(& &1["pid"])

    recent =
      state.recent_speakers
      |> Enum.reject(fn {_pid, ts} -> now_ms - ts > @recent_speaker_window_ms end)
      |> Map.new()
      |> then(fn map ->
        Enum.reduce(active_pids, map, fn pid, acc -> Map.put(acc, pid, now_ms) end)
      end)

    current_seg =
      case state.current_seg do
        nil ->
          nil

        seg ->
          counts =
            Enum.reduce(active_pids, seg.speaker_counts, fn pid, acc ->
              Map.update(acc, pid, 1, &(&1 + 1))
            end)

          %{seg | speaker_counts: counts}
      end

    {:noreply, %{state | recent_speakers: recent, current_seg: current_seg}}
  end

  defp handle_signal_event(state, %{"type" => "ticket_refresh", "ticket" => ticket} = msg)
       when is_binary(ticket) and ticket != "" do
    {:noreply, %{state | ticket: ticket, exp_utc_s: msg["exp_utc_s"] || state.exp_utc_s}}
  end

  defp handle_signal_event(state, %{"type" => "move"} = msg) do
    old_pop_id = state.current_pop_id

    raw_pops =
      case List.wrap(msg["candidate_pops"]) do
        [] -> state.candidate_pops
        list -> list
      end

    filtered_pops =
      if is_binary(old_pop_id) and old_pop_id != "" do
        case Enum.reject(raw_pops, &(pop_id_of(&1) == old_pop_id)) do
          [] -> raw_pops
          others -> others
        end
      else
        raw_pops
      end

    state =
      state
      |> flush_segmenter()
      |> close_ws_and_media()
      |> Map.merge(%{
        candidate_pops: filtered_pops,
        pop_index: 0,
        pending_pop_index: 0,
        pop_migrated_on_welcome?: false
      })

    # Always count `move` against reconnect_attempts and apply exponential backoff
    # while halting the remainder of the old TCP chunk (drops coalesced `:close`).
    case schedule_reconnect_or_stop(state, :move) do
      {:noreply, next_state} -> {:halt_ws, next_state}
      stop -> stop
    end
  end

  defp handle_signal_event(state, %{"type" => "meeting_ended"}) do
    state = %{state | ended_reason: "meeting_ended"}

    SystemsRuntime.Proc.send(
      state.session_pid,
      {:monoid_link_listener_ended, state.call_id, "meeting_ended"}
    )

    state = start_drain(state, state.drain_timeout_ms, true)
    maybe_finish_drain(state)
  end

  defp handle_signal_event(state, %{"type" => "kicked"}) do
    state = %{state | ended_reason: "kicked"}

    SystemsRuntime.Proc.send(
      state.session_pid,
      {:monoid_link_listener_kicked, state.call_id, "kicked"}
    )

    {:stop, :normal, cleanup_all(%{state | stopping?: true})}
  end

  defp handle_signal_event(state, _msg), do: {:noreply, state}

  defp handle_ws_disconnect(state, reason) do
    if state.stopping? or state.draining? or state.billing_exhausted? do
      {:noreply, close_ws_and_media(state)}
    else
      Logger.warning("monoid_link_listener_ws_disconnected reason=#{safe_reason(reason)}")
      state = state |> flush_segmenter() |> close_ws_and_media()

      if ticket_expiring_soon?(state.exp_utc_s) do
        request_ticket_refresh_or_stop(state)
      else
        schedule_reconnect_or_stop(state, reason)
      end
    end
  end

  defp schedule_reconnect(state, _reason) do
    attempt = state.reconnect_attempts + 1

    if attempt > @max_reconnect_attempts do
      state
    else
      delay = min(state.reconnect_base_ms * trunc(:math.pow(2, attempt - 1)), @reconnect_max_ms)
      if state.reconnect_timer, do: _ = SystemsClock.cancel_timer(state.reconnect_timer)
      timer = SystemsClock.send_after(SystemsRuntime.Proc.self(), :reconnect_pop, delay)
      %{state | reconnect_attempts: attempt, reconnect_timer: timer}
    end
  end

  defp schedule_reconnect_or_stop(state, reason) do
    if state.reconnect_attempts >= @max_reconnect_attempts do
      Logger.warning("monoid_link_listener_reconnect_exhausted reason=#{safe_reason(reason)}")
      {:stop, :normal, cleanup_all(state)}
    else
      {:noreply, schedule_reconnect(state, reason)}
    end
  end

  defp handle_refreshed_ticket(state, call_id, {:ok, ticket_map}) when is_map(ticket_map) do
    ticket_call_id = ticket_map["call_id"] || ticket_map[:call_id]

    if is_binary(ticket_call_id) and ticket_call_id != "" and ticket_call_id != call_id do
      Logger.warning("monoid_link_listener_ticket_call_mismatch")
      {:stop, :normal, cleanup_all(%{state | stopping?: true})}
    else
      new_pops =
        case List.wrap(ticket_map["candidate_pops"] || ticket_map[:candidate_pops]) do
          [] -> state.candidate_pops
          list -> list
        end

      # Rotate to the next PoP when the previous PoP already rejected with 401/403.
      target_idx =
        case state.last_auth_failed_pop_index do
          idx when is_integer(idx) and length(new_pops) > 1 ->
            rem(idx + 1, length(new_pops))

          _ ->
            0
        end

      next_state = %{
        state
        | ticket: ticket_map["ticket"] || ticket_map[:ticket] || state.ticket,
          exp_utc_s: ticket_map["exp_utc_s"] || ticket_map[:exp_utc_s],
          candidate_pops: new_pops,
          pending_pop_index: target_idx
      }

      schedule_reconnect_or_stop(next_state, :ticket_refreshed)
    end
  end

  defp handle_refreshed_ticket(state, _call_id, {:error, :no_active_meeting}) do
    state = %{state | ended_reason: "no_active_meeting"}

    SystemsRuntime.Proc.send(
      state.session_pid,
      {:monoid_link_listener_ended, state.call_id, "no_active_meeting"}
    )

    state = start_drain(state, state.drain_timeout_ms, true)
    maybe_finish_drain(state)
  end

  defp handle_refreshed_ticket(state, _call_id, _error) do
    schedule_reconnect_or_stop(state, :ticket_refresh_failed)
  end

  defp request_ticket_refresh_or_stop(%{awaiting_ticket?: true} = state), do: {:noreply, state}

  defp request_ticket_refresh_or_stop(state) do
    if state.reconnect_attempts >= @max_reconnect_attempts do
      Logger.warning("monoid_link_listener_reconnect_exhausted reason=ticket_refresh")
      {:stop, :normal, cleanup_all(state)}
    else
      if state.ticket_wait_timer, do: _ = SystemsClock.cancel_timer(state.ticket_wait_timer)

      timer =
        SystemsClock.send_after(
          SystemsRuntime.Proc.self(),
          :ticket_refresh_timeout,
          state.handshake_timeout_ms
        )

      SystemsRuntime.Proc.send(
        state.session_pid,
        {:monoid_link_refresh_ticket, state.call_id, SystemsRuntime.Proc.self()}
      )

      {:noreply, %{state | awaiting_ticket?: true, ticket_wait_timer: timer}}
    end
  end

  defp ticket_expiring_soon?(exp_utc_s) when is_integer(exp_utc_s) do
    now_s = div(SystemsClock.system_time(:millisecond), 1_000)
    exp_utc_s - now_s <= @ticket_expiry_margin_s
  end

  defp ticket_expiring_soon?(_), do: false

  defp upgrade_failure_status(%Mint.WebSocket.UpgradeFailureError{status_code: code}, _fallback),
    do: code

  defp upgrade_failure_status(_reason, fallback), do: fallback

  defp send_ws_json(state, payload) when is_map(payload) do
    send_ws_frame(state, {:text, Jason.encode!(payload)})
  end

  defp send_ws_frame(%{ws: %Mint.WebSocket{} = ws, ws_conn: conn, ws_ref: ref} = state, frame)
       when not is_nil(conn) and not is_nil(ref) do
    with {:ok, ws, bytes} <- Mint.WebSocket.encode(ws, frame),
         {:ok, conn} <- Mint.WebSocket.stream_request_body(conn, ref, bytes) do
      {:ok, %{state | ws: ws, ws_conn: conn}}
    else
      {:error, %Mint.WebSocket{} = ws, _reason} -> {:error, %{state | ws: ws}}
      {:error, conn, _reason} -> {:error, %{state | ws_conn: conn}}
    end
  end

  defp send_ws_frame(state, _frame), do: {:error, state}

  defp arm_ws_ping(state) do
    if state.ws_ping_timer, do: _ = SystemsClock.cancel_timer(state.ws_ping_timer)

    timer =
      SystemsClock.send_after(SystemsRuntime.Proc.self(), :ws_ping, state.ws_ping_interval_ms)

    %{state | ws_ping_timer: timer}
  end

  defp arm_handshake_timer(state) do
    if state.handshake_timer, do: _ = SystemsClock.cancel_timer(state.handshake_timer)

    timer =
      SystemsClock.send_after(
        SystemsRuntime.Proc.self(),
        :handshake_timeout,
        state.handshake_timeout_ms
      )

    %{state | handshake_timer: timer}
  end

  defp arm_srtp_stable_timer(state) do
    if state.srtp_stable_timer, do: _ = SystemsClock.cancel_timer(state.srtp_stable_timer)

    timer =
      SystemsClock.send_after(
        SystemsRuntime.Proc.self(),
        :srtp_stable,
        state.srtp_stable_ms
      )

    %{state | srtp_stable_timer: timer}
  end

  # ---- Media transport (ICE-Lite TCP + STUN + ExDTLS + ExLibSRTP + ExRTP) ----

  defp connect_media_tcp(state, answer) do
    state = close_media(state)

    with {:ok, [ip_tuple | _]} <-
           PublicHostPolicy.resolve_addresses(answer.ip,
             allow_private: state.allow_private_endpoints?,
             resolver: state.host_resolver
           ),
         {:ok, sock} <-
           :gen_tcp.connect(
             ip_tuple,
             answer.tcp_port,
             [
               :binary,
               active: :once,
               nodelay: true,
               send_timeout: @tcp_send_timeout_ms,
               send_timeout_close: true
             ],
             @tcp_connect_timeout_ms
           ) do
      {:ok,
       %{
         state
         | tcp_socket: sock,
           tcp_buffer: <<>>,
           remote_sdp: answer,
           media_phase: :stun_connecting,
           stun_attempts: 0
       }}
    else
      {:error, reason} -> {:error, {:tcp_connect_failed, reason}}
    end
  end

  defp send_stun_request(state, nominate?) do
    tx_id = SystemsRuntime.Proc.random_bytes(12)

    packet =
      build_stun_binding_request(
        tx_id,
        state.remote_sdp.ice_ufrag,
        state.local_ufrag,
        state.remote_sdp.ice_pwd,
        nominate?: nominate?
      )

    state = send_tcp_frames(state, [packet])

    if nominate? do
      if state.stun_retry_timer, do: _ = SystemsClock.cancel_timer(state.stun_retry_timer)
      timer = SystemsClock.send_after(SystemsRuntime.Proc.self(), :stun_retry, @stun_retry_ms)

      %{
        state
        | stun_tx_id: tx_id,
          stun_attempts: state.stun_attempts + 1,
          stun_retry_timer: timer
      }
    else
      %{state | stun_tx_id: tx_id}
    end
  end

  defp arm_stun_keepalive(state) do
    if state.stun_keepalive_timer, do: _ = SystemsClock.cancel_timer(state.stun_keepalive_timer)

    timer =
      SystemsClock.send_after(SystemsRuntime.Proc.self(), :stun_keepalive, @stun_keepalive_ms)

    %{state | stun_keepalive_timer: timer}
  end

  defp handle_media_datagram(state, <<first, _::binary>> = datagram) when first in 0..1 do
    case verify_stun_binding_response(datagram, state.stun_tx_id, state.remote_sdp.ice_pwd) do
      {:ok, _mapped} ->
        if state.stun_retry_timer, do: _ = SystemsClock.cancel_timer(state.stun_retry_timer)

        if state.media_phase == :stun_connecting do
          start_dtls_handshake(%{state | stun_retry_timer: nil})
        else
          {:ok, %{state | stun_retry_timer: nil}}
        end

      {:error, :stun_tx_mismatch} ->
        # Late response to an earlier STUN retry; ignore without disconnecting.
        {:ok, state}

      {:error, reason} ->
        if state.media_phase == :stun_connecting do
          {:error, reason, state}
        else
          {:ok, state}
        end
    end
  end

  defp handle_media_datagram(%{dtls: dtls} = state, <<first, _::binary>> = datagram)
       when not is_nil(dtls) and first in 20..63 do
    case ExDTLS.handle_data(dtls, datagram) do
      {:handshake_packets, packets, timeout} ->
        state = state |> send_tcp_frames(packets) |> arm_dtls_timer(timeout)
        {:ok, %{state | media_phase: :dtls_connecting}}

      {:handshake_finished, lkm, rkm, profile, packets} ->
        finish_dtls_handshake(state, lkm, rkm, profile, packets)

      {:handshake_finished, lkm, rkm, profile} ->
        finish_dtls_handshake(state, lkm, rkm, profile, [])

      :handshake_want_read ->
        {:ok, state}

      {:ok, _app_data} ->
        {:ok, state}

      {:error, :peer_closed_for_writing} ->
        {:error, :dtls_closed, state}

      {:error, reason} ->
        {:error, {:dtls, reason}, state}
    end
  end

  defp handle_media_datagram(
         %{media_phase: :srtp_ready, in_srtp: srtp} = state,
         <<first, second, _::binary>> = datagram
       )
       when first in 128..191 do
    if second in 192..223 do
      {:ok, state}
    else
      case ExLibSRTP.unprotect(srtp, datagram) do
        {:ok, raw_rtp} -> {:ok, handle_rtp_packet(state, raw_rtp)}
        {:error, _reason} -> {:ok, state}
      end
    end
  end

  defp handle_media_datagram(state, _datagram), do: {:ok, state}

  defp start_dtls_handshake(state) do
    dtls_opts =
      Keyword.merge(
        [
          mode: :client,
          dtls_srtp: true,
          pkey: state.local_pkey,
          cert: state.local_cert,
          verify_peer: true
        ],
        state.dtls_opts
      )

    dtls = ExDTLS.init(dtls_opts)
    {:ok, packets, timeout} = ExDTLS.do_handshake(dtls)

    state =
      %{state | dtls: dtls, media_phase: :dtls_connecting}
      |> send_tcp_frames(packets)
      |> arm_dtls_timer(timeout)

    {:ok, state}
  end

  defp finish_dtls_handshake(state, _lkm, rkm, profile, packets) do
    peer_cert = ExDTLS.get_peer_cert(state.dtls)

    actual_fp =
      if is_binary(peer_cert),
        do: peer_cert |> ExDTLS.get_cert_fingerprint() |> colon_hex_fingerprint(),
        else: nil

    if is_binary(actual_fp) and actual_fp == state.remote_sdp.fingerprint do
      {:ok, crypto} = ExLibSRTP.Policy.crypto_profile_from_dtls_srtp_protection_profile(profile)
      in_srtp = ExLibSRTP.new()

      :ok =
        ExLibSRTP.add_stream(in_srtp, %ExLibSRTP.Policy{
          ssrc: :any_inbound,
          key: rkm,
          rtp: crypto,
          rtcp: crypto
        })

      if state.dtls_timer, do: _ = SystemsClock.cancel_timer(state.dtls_timer)
      if state.handshake_timer, do: _ = SystemsClock.cancel_timer(state.handshake_timer)

      state =
        state
        |> send_tcp_frames(packets)
        |> Map.merge(%{
          media_phase: :srtp_ready,
          in_srtp: in_srtp,
          dtls_timer: nil,
          handshake_timer: nil
        })
        |> arm_stun_keepalive()
        |> arm_srtp_stable_timer()

      {:ok, state}
    else
      {:error, :dtls_fingerprint_mismatch, state}
    end
  end

  defp send_tcp_frames(%{tcp_socket: nil} = state, _packets), do: state

  defp send_tcp_frames(%{tcp_socket: sock} = state, packets) when is_list(packets) do
    for packet <- packets, is_binary(packet) do
      with {:ok, framed} <- rfc4571_encode(packet) do
        _ = :gen_tcp.send(sock, framed)
      end
    end

    state
  end

  defp arm_dtls_timer(state, timeout) do
    if state.dtls_timer, do: _ = SystemsClock.cancel_timer(state.dtls_timer)
    timer = SystemsClock.send_after(SystemsRuntime.Proc.self(), :dtls_timeout, timeout)
    %{state | dtls_timer: timer}
  end

  # ---- RTP -> Opus decode -> 16 kHz PCM -> Segmenter -> Speaker attribution ----

  defp handle_rtp_packet(state, raw_rtp) do
    case ExRTP.Packet.decode(raw_rtp) do
      {:ok, packet} ->
        pt_match? = packet.payload_type == state.remote_sdp.audio_pt

        ssrc_match? =
          is_nil(state.remote_sdp.audio_ssrc) or packet.ssrc == state.remote_sdp.audio_ssrc

        if pt_match? and ssrc_match? and byte_size(packet.payload) > 2 do
          decode_and_segment_opus(state, packet.timestamp, packet.payload)
        else
          state
        end

      {:error, _} ->
        state
    end
  end

  defp decode_and_segment_opus(state, rtp_ts, opus_payload) do
    with {:ok, _cfg, stereo_flag, _packing} <- OpusUtil.parse_toc_byte(opus_payload),
         channels = OpusUtil.parse_channels(stereo_flag),
         state = ensure_opus_decoder(state, channels),
         {:ok, pcm48} <- safe_decode_opus(state.opus_decoder, opus_payload) do
      pcm16 = downsample_48k_to_16k_mono(pcm48, channels)
      decoded_samples = div(byte_size(pcm16), 2)

      start_sample =
        case state.last_rtp_ts do
          nil ->
            state.rtp_cursor_sample

          prev_ts ->
            delta48 = rem(rtp_ts - prev_ts + 0x1_0000_0000, 0x1_0000_0000)

            if delta48 > 0 and delta48 < @opus_sample_rate * 10 do
              max(
                state.rtp_cursor_sample,
                state.rtp_cursor_sample + div(delta48, 3) - decoded_samples
              )
            else
              state.rtp_cursor_sample
            end
        end

      {segmenter, actions} = Segmenter.push(state.segmenter, start_sample, pcm16)

      %{
        state
        | segmenter: segmenter,
          rtp_cursor_sample: start_sample + decoded_samples,
          last_rtp_ts: rtp_ts
      }
      |> apply_segmenter_actions(actions)
      |> arm_idle_flush()
    else
      _ -> state
    end
  end

  defp ensure_opus_decoder(%{opus_channels: channels, opus_decoder: dec} = state, channels)
       when not is_nil(dec),
       do: state

  defp ensure_opus_decoder(state, channels) do
    decoder = OpusDecoder.create(@opus_sample_rate, channels)
    %{state | opus_decoder: decoder, opus_channels: channels}
  end

  defp safe_decode_opus(decoder, payload) do
    {:ok, OpusDecoder.decode_packet(decoder, payload)}
  rescue
    _ -> {:error, :opus_decode_failed}
  end

  defp arm_idle_flush(%{segmenter: %Segmenter{open?: true}} = state) do
    if state.idle_flush_timer, do: _ = SystemsClock.cancel_timer(state.idle_flush_timer)
    token = SystemsRuntime.Proc.make_ref()

    timer =
      SystemsClock.send_after(
        SystemsRuntime.Proc.self(),
        {:audio_idle_flush, token},
        @audio_idle_flush_ms
      )

    %{state | idle_flush_timer: timer, idle_flush_token: token}
  end

  defp arm_idle_flush(state) do
    if state.idle_flush_timer, do: _ = SystemsClock.cancel_timer(state.idle_flush_timer)
    %{state | idle_flush_timer: nil, idle_flush_token: nil}
  end

  defp flush_segmenter(state) do
    if state.idle_flush_timer, do: _ = SystemsClock.cancel_timer(state.idle_flush_timer)
    {segmenter, actions} = Segmenter.flush(state.segmenter)

    %{state | segmenter: segmenter, idle_flush_timer: nil, idle_flush_token: nil}
    |> apply_segmenter_actions(actions)
  end

  defp apply_segmenter_actions(state, actions) do
    Enum.reduce(actions, state, fn
      {:open, start_sample}, acc ->
        seeded =
          if has_remote_pop_participants?(acc),
            do: %{},
            else: seed_recent_speakers(acc.recent_speakers, acc.self_pid)

        %{acc | current_seg: %{start_sample: start_sample, chunks: [], speaker_counts: seeded}}

      {:audio, chunk}, %{current_seg: %{} = seg} = acc ->
        %{acc | current_seg: %{seg | chunks: [chunk | seg.chunks]}}

      :seal, %{current_seg: %{} = seg} = acc ->
        seal_segment(%{acc | current_seg: nil}, seg)

      _action, acc ->
        acc
    end)
  end

  defp has_remote_pop_participants?(%{current_pop_id: nil}), do: false

  defp has_remote_pop_participants?(state) do
    Enum.any?(state.participant_pops, fn {pid, pop_id} ->
      pid != state.self_pid and is_binary(pop_id) and pop_id != "" and
        pop_id != state.current_pop_id
    end)
  end

  defp seed_recent_speakers(recent_speakers, self_pid) do
    now_ms = SystemsClock.monotonic_time(:millisecond)

    recent_speakers
    |> Enum.filter(fn {pid, ts} ->
      pid != self_pid and now_ms - ts <= @recent_speaker_window_ms
    end)
    |> Map.new(fn {pid, _ts} -> {pid, 1} end)
  end

  defp seal_segment(%{billing_exhausted?: true} = state, _seg), do: state

  defp seal_segment(state, seg) do
    pcm = seg.chunks |> Enum.reverse() |> IO.iodata_to_binary()
    voiced = Segmenter.voiced_seconds(pcm)

    if voiced < state.min_voiced_seconds do
      state
    else
      seq = state.seg_seq
      start_ms = state.time_offset_ms + div(seg.start_sample * 1_000, @pcm_sample_rate)
      duration_ms = div(div(byte_size(pcm), 2) * 1_000, @pcm_sample_rate)
      end_ms = start_ms + duration_ms
      speaker = select_speaker_label(seg.speaker_counts, state.participant_names, state.self_pid)

      item = %{
        seq: seq,
        start_ms: start_ms,
        end_ms: end_ms,
        speaker: speaker,
        pcm: pcm
      }

      %{state | seg_seq: seq + 1}
      |> enqueue_transcription(item)
      |> maybe_dispatch_transcriptions()
    end
  end

  # ---- Bounded billed transcription queue (listener-owned MediaBilling holds) ----

  defp enqueue_transcription(state, item) do
    {queue, len, dropped?} =
      if state.transcribe_queue_len >= @max_transcribe_queue do
        Logger.warning("monoid_link_listener_asr_queue_full dropped_oldest=true")
        {{:value, _dropped}, trimmed} = :queue.out(state.transcribe_queue)
        {:queue.in(item, trimmed), state.transcribe_queue_len, true}
      else
        {:queue.in(item, state.transcribe_queue), state.transcribe_queue_len + 1, false}
      end

    state = %{state | transcribe_queue: queue, transcribe_queue_len: len}

    if dropped? do
      SystemsRuntime.Proc.send(
        state.session_pid,
        {:monoid_link_audio_transcript_dropped, state.call_id, 1}
      )

      %{state | dropped_chunks_count: state.dropped_chunks_count + 1}
    else
      state
    end
  end

  defp maybe_dispatch_transcriptions(%{billing_exhausted?: true} = state), do: state

  defp maybe_dispatch_transcriptions(state) do
    if map_size(state.in_flight_tasks) < @max_transcribe_concurrency and
         state.transcribe_queue_len > 0 do
      {{:value, item}, rest} = :queue.out(state.transcribe_queue)

      state = %{
        state
        | transcribe_queue: rest,
          transcribe_queue_len: state.transcribe_queue_len - 1
      }

      case start_transcription_task(state, item) do
        {:ok, next_state} ->
          maybe_dispatch_transcriptions(next_state)

        {:retry, next_state} ->
          next_state
      end
    else
      state
    end
  end

  defp start_transcription_task(state, item) do
    listener_pid = SystemsRuntime.Proc.self()
    task_ref = SystemsRuntime.Proc.make_ref()
    call_id = state.call_id
    instance_id = state.instance_id
    workspace = state.workspace
    asr_opts = state.asr_opts

    billing_ctx = %{
      agent_id: workspace["router_agent_id"],
      session_id: "monoid_link_meeting:" <> call_id,
      tool_call_id: "seg:" <> call_id <> ":" <> instance_id <> ":" <> Integer.to_string(item.seq),
      billing_context: %{"billing_account_id" => workspace["billing_account_id"]}
    }

    meta =
      item
      |> Map.take([:seq, :start_ms, :end_ms, :speaker])
      |> Map.merge(%{instance_id: instance_id, instance_seq: state.instance_seq})

    admit_fun = fn seconds, acquire ->
      worker = SystemsRuntime.Proc.self()
      mref = SystemsRuntime.Proc.monitor(listener_pid)
      SystemsRuntime.Proc.send(listener_pid, {:asr_admit, task_ref, worker, seconds, acquire})

      try do
        SystemsRuntime.Proc.receive do
          {:asr_admitted, ^task_ref} ->
            :ok

          {:DOWN, ^mref, :process, ^listener_pid, _reason} ->
            exit(:listener_down)
        end
      after
        SystemsRuntime.Proc.demonitor(mref, [:flush])
      end
    end

    fun = fn ->
      result =
        try do
          wav = AgentAudioTranscriber.pcm_to_wav(item.pcm)

          upload_opts =
            Keyword.merge(asr_opts,
              purpose: :meeting_segment,
              media_billing_context: billing_ctx,
              admit_media: admit_fun
            )

          AgentAudioTranscriber.transcribe_upload(
            [wav],
            byte_size(wav),
            "meeting-segment.wav",
            upload_opts
          )
        rescue
          error -> {:error, {:asr_exception, error.__struct__}}
        catch
          kind, _reason -> {:error, {:asr_catch, kind}}
        end

      SystemsRuntime.Proc.send(listener_pid, {:transcribe_done, task_ref, meta, result})
    end

    case start_monitored_task(state.asr_task_supervisor, fun) do
      {:ok, pid, mon_ref} ->
        info = %{pid: pid, mon_ref: mon_ref, meta: meta, held_job: nil, held_seconds: 0}
        {:ok, %{state | in_flight_tasks: Map.put(state.in_flight_tasks, task_ref, info)}}

      {:error, :max_children} ->
        Logger.warning("monoid_link_listener_asr_pool_full retrying=true")
        requeued = :queue.in_r(item, state.transcribe_queue)
        if state.asr_retry_timer, do: _ = SystemsClock.cancel_timer(state.asr_retry_timer)

        timer =
          SystemsClock.send_after(SystemsRuntime.Proc.self(), :asr_retry, state.asr_retry_ms)

        {:retry,
         %{
           state
           | transcribe_queue: requeued,
             transcribe_queue_len: state.transcribe_queue_len + 1,
             asr_retry_timer: timer
         }}

      {:error, reason} ->
        Logger.warning("monoid_link_listener_asr_start_failed reason=#{safe_reason(reason)}")
        {:ok, state}
    end
  end

  defp safe_acquire(acquire) do
    acquire.()
  rescue
    error -> {:error, error.__struct__}
  catch
    kind, _ -> {:error, kind}
  end

  defp settle_held_job(%{held_job: nil}, result), do: result

  defp settle_held_job(%{held_job: job, held_seconds: seconds}, {:ok, _} = ok_result) do
    case MediaBilling.settle(job, seconds) do
      :ok ->
        ok_result

      {:error, reason} ->
        safe_fail_media_job(job)
        {:error, {:asr_billing, reason}}
    end
  rescue
    error ->
      safe_fail_media_job(job)
      {:error, {:asr_billing, error.__struct__}}
  end

  defp settle_held_job(%{held_job: job}, other) do
    safe_fail_media_job(job)
    other
  end

  defp maybe_fail_held_job(%{held_job: nil}), do: :ok
  defp maybe_fail_held_job(%{held_job: job}), do: safe_fail_media_job(job)

  defp safe_fail_media_job(job) do
    _ = MediaBilling.fail(job)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp handle_transcribe_result(state, _meta, {:error, {:asr_billing, reason}})
       when reason in @fatal_billing_reasons do
    halt_for_billing(state, reason)
  end

  defp handle_transcribe_result(state, _meta, {:error, {:asr_billing, reason}}) do
    errors = state.consecutive_billing_errors + 1

    Logger.warning(
      "monoid_link_listener_billing_transient_error reason=#{safe_reason(reason)} count=#{errors}"
    )

    if errors >= @max_consecutive_billing_errors do
      halt_for_billing(
        %{state | consecutive_billing_errors: errors},
        :billing_temporarily_unavailable
      )
    else
      state = maybe_dispatch_transcriptions(%{state | consecutive_billing_errors: errors})
      if state.draining?, do: maybe_finish_drain(state), else: {:noreply, state}
    end
  end

  defp handle_transcribe_result(state, meta, {:ok, %{transcript: text}}) when is_binary(text) do
    state = %{state | consecutive_billing_errors: 0}
    words = strip_leading_timestamp(text)

    if words != "" and not state.billing_exhausted? do
      entry = %{
        instance_id: meta.instance_id,
        instance_seq: meta.instance_seq,
        seq: meta.seq,
        start_ms: meta.start_ms,
        end_ms: meta.end_ms,
        speaker: meta.speaker,
        words: words
      }

      SystemsRuntime.Proc.send(
        state.session_pid,
        {:monoid_link_audio_transcript, state.call_id, entry}
      )
    end

    state = maybe_dispatch_transcriptions(state)
    if state.draining?, do: maybe_finish_drain(state), else: {:noreply, state}
  end

  defp handle_transcribe_result(state, _meta, {:error, reason}) do
    Logger.warning("monoid_link_listener_asr_failed reason=#{safe_reason(reason)}")
    state = maybe_dispatch_transcriptions(state)
    if state.draining?, do: maybe_finish_drain(state), else: {:noreply, state}
  end

  defp handle_transcribe_result(state, _meta, _other) do
    state = maybe_dispatch_transcriptions(state)
    if state.draining?, do: maybe_finish_drain(state), else: {:noreply, state}
  end

  defp halt_for_billing(state, reason) do
    Logger.warning("monoid_link_listener_billing_halted reason=#{safe_reason(reason)}")

    if not state.billing_exhausted? do
      SystemsRuntime.Proc.send(
        state.session_pid,
        {:monoid_link_billing_exhausted, state.call_id, reason}
      )
    end

    state =
      cleanup_all(%{
        state
        | billing_exhausted?: true,
          stopping?: true,
          transcribe_queue: :queue.new(),
          transcribe_queue_len: 0
      })

    state =
      if state.drain_waiter do
        SystemsRuntime.Server.reply(state.drain_waiter, :ok)
        %{state | drain_waiter: nil}
      else
        state
      end

    if state.drain_notify? do
      SystemsRuntime.Proc.send(state.session_pid, {:monoid_link_listener_drained, state.call_id})
    end

    {:stop, :normal, state}
  end

  # ---- Drain & Cleanup ----

  defp start_drain(state, timeout_ms, notify?) do
    state =
      state
      |> close_ws_and_media()
      |> flush_segmenter()

    timer =
      if state.drain_timer do
        state.drain_timer
      else
        SystemsClock.send_after(SystemsRuntime.Proc.self(), :drain_timeout, timeout_ms)
      end

    %{state | draining?: true, drain_notify?: state.drain_notify? or notify?, drain_timer: timer}
  end

  defp maybe_finish_drain(state) do
    if map_size(state.in_flight_tasks) == 0 and state.transcribe_queue_len == 0 do
      finish_drain(state)
    else
      {:noreply, state}
    end
  end

  defp finish_drain(state) do
    if state.drain_timer, do: _ = SystemsClock.cancel_timer(state.drain_timer)
    waiter = state.drain_waiter
    notify? = state.drain_notify?
    call_id = state.call_id
    session_pid = state.session_pid

    state =
      cleanup_all(%{
        state
        | drain_timer: nil,
          drain_waiter: nil,
          drain_notify?: false,
          stopping?: true
      })

    if waiter, do: SystemsRuntime.Server.reply(waiter, :ok)

    if notify?,
      do: SystemsRuntime.Proc.send(session_pid, {:monoid_link_listener_drained, call_id})

    {:stop, :normal, state}
  end

  defp cleanup_all(state) do
    if state.drain_timer, do: _ = SystemsClock.cancel_timer(state.drain_timer)
    if state.idle_flush_timer, do: _ = SystemsClock.cancel_timer(state.idle_flush_timer)
    if state.reconnect_timer, do: _ = SystemsClock.cancel_timer(state.reconnect_timer)
    if state.ticket_wait_timer, do: _ = SystemsClock.cancel_timer(state.ticket_wait_timer)
    if state.alone_timer, do: _ = SystemsClock.cancel_timer(state.alone_timer)
    if state.asr_retry_timer, do: _ = SystemsClock.cancel_timer(state.asr_retry_timer)
    if state.session_mon_ref, do: SystemsRuntime.Proc.demonitor(state.session_mon_ref, [:flush])
    _ = release_and_kill_in_flight_tasks(state)

    state
    |> close_ws_and_media()
    |> Map.merge(%{
      drain_timer: nil,
      idle_flush_timer: nil,
      idle_flush_token: nil,
      reconnect_timer: nil,
      ticket_wait_timer: nil,
      alone_timer: nil,
      asr_retry_timer: nil,
      session_mon_ref: nil,
      in_flight_tasks: %{},
      transcribe_queue: :queue.new(),
      transcribe_queue_len: 0,
      opus_decoder: nil,
      opus_channels: nil,
      current_seg: nil
    })
  end

  defp close_ws_and_media(state) do
    if state.ws_ping_timer, do: _ = SystemsClock.cancel_timer(state.ws_ping_timer)
    if state.handshake_timer, do: _ = SystemsClock.cancel_timer(state.handshake_timer)
    if state.srtp_stable_timer, do: _ = SystemsClock.cancel_timer(state.srtp_stable_timer)

    if state.ws_conn do
      _ = safe_close_mint(state.ws_conn)
    end

    state
    |> close_media()
    |> Map.merge(%{
      ws_ping_timer: nil,
      handshake_timer: nil,
      srtp_stable_timer: nil,
      ws_conn: nil,
      ws_ref: nil,
      ws: nil,
      ws_phase: :closed,
      ws_buffered_data: []
    })
  end

  defp close_media(state) do
    if state.stun_retry_timer, do: _ = SystemsClock.cancel_timer(state.stun_retry_timer)
    if state.stun_keepalive_timer, do: _ = SystemsClock.cancel_timer(state.stun_keepalive_timer)
    if state.dtls_timer, do: _ = SystemsClock.cancel_timer(state.dtls_timer)

    if state.tcp_socket do
      _ = :gen_tcp.close(state.tcp_socket)
    end

    %{
      state
      | tcp_socket: nil,
        tcp_buffer: <<>>,
        media_phase: :idle,
        stun_retry_timer: nil,
        stun_keepalive_timer: nil,
        dtls_timer: nil,
        dtls: nil,
        in_srtp: nil
    }
  end

  defp safe_close_mint(conn) do
    Mint.HTTP.close(conn)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp release_and_kill_in_flight_tasks(state) do
    for {_ref, info} <- state.in_flight_tasks do
      maybe_fail_held_job(info)
      kill_task_entry(info)
    end

    state
  end

  defp kill_task_entry(%{pid: pid, mon_ref: mon_ref}) do
    if is_reference(mon_ref), do: SystemsRuntime.Proc.demonitor(mon_ref, [:flush])
    SystemsRuntime.Proc.exit(pid, :kill)
    :ok
  end

  defp start_monitored_task(task_supervisor, fun) do
    case SystemsRuntime.TaskSupervisor.start_child(task_supervisor, fun) do
      {:ok, pid} ->
        mon_ref = SystemsRuntime.Proc.monitor(pid)
        {:ok, pid, mon_ref}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ---- Participants / PoP selection ----

  defp replace_participants(list) when is_list(list) do
    list
    |> Enum.take(@max_participants)
    |> Enum.reduce({%{}, %{}}, fn
      %{"pid" => pid} = entry, {names, pops} when is_binary(pid) and pid != "" ->
        names =
          case entry["display_name"] do
            dn when is_binary(dn) ->
              trimmed = String.trim(dn)
              if trimmed != "", do: Map.put(names, pid, trimmed), else: names

            _ ->
              names
          end

        pops =
          case entry["pop_id"] do
            pop_id when is_binary(pop_id) and pop_id != "" -> Map.put(pops, pid, pop_id)
            _ -> pops
          end

        {names, pops}

      _, acc ->
        acc
    end)
  end

  defp replace_participants(_), do: {%{}, %{}}

  defp maybe_best_pop_index(%{pop_migrated_on_welcome?: true}), do: :keep

  defp maybe_best_pop_index(state) do
    counts =
      state.participant_pops
      |> Enum.reject(fn {pid, _pop_id} -> pid == state.self_pid end)
      |> Enum.frequencies_by(fn {_pid, pop_id} -> pop_id end)

    current_count = Map.get(counts, state.current_pop_id, 0)

    best =
      state.candidate_pops
      |> Enum.with_index()
      |> Enum.map(fn {pop, idx} -> {pop_id_of(pop), idx, Map.get(counts, pop_id_of(pop), 0)} end)
      |> Enum.filter(fn {pop_id, _idx, count} -> is_binary(pop_id) and count > 0 end)
      |> Enum.sort_by(fn {_pop_id, idx, count} -> {-count, idx} end)
      |> List.first()

    case best do
      {best_pop_id, target_idx, best_count}
      when best_pop_id != state.current_pop_id and best_count > current_count ->
        {:switch, target_idx}

      _ ->
        :keep
    end
  end

  defp pop_id_of(pop) when is_map(pop), do: pop["pop_id"] || pop[:pop_id]
  defp pop_id_of(_), do: nil

  defp update_alone_timer(state) do
    other_count =
      state.participant_names
      |> Map.keys()
      |> Kernel.++(Map.keys(state.participant_pops))
      |> Enum.uniq()
      |> Enum.count(&(&1 != state.self_pid))

    saw_other? = state.saw_other_participant? or other_count > 0

    alone_timer =
      cond do
        not saw_other? ->
          if state.alone_timer, do: _ = SystemsClock.cancel_timer(state.alone_timer)
          nil

        other_count > 0 ->
          if state.alone_timer, do: _ = SystemsClock.cancel_timer(state.alone_timer)
          nil

        is_reference(state.alone_timer) ->
          state.alone_timer

        true ->
          SystemsClock.send_after(
            SystemsRuntime.Proc.self(),
            :alone_timeout,
            state.alone_timeout_ms
          )
      end

    %{state | saw_other_participant?: saw_other?, alone_timer: alone_timer}
  end

  # ---- SDP / STUN helpers ----

  defp find_attr(lines, prefix) do
    case Enum.find_value(lines, fn line ->
           if String.starts_with?(line, prefix),
             do: String.trim_leading(line, prefix),
             else: nil
         end) do
      nil -> {:error, {:missing_sdp_attr, prefix}}
      "" -> {:error, {:empty_sdp_attr, prefix}}
      val -> {:ok, val}
    end
  end

  defp find_passive_tcp_candidate(lines) do
    Enum.find_value(lines, {:error, :missing_tcp_candidate}, fn line ->
      if String.starts_with?(line, "a=candidate:") do
        tokens = line |> String.trim_leading("a=candidate:") |> String.split(~r/\s+/, trim: true)

        case tokens do
          [_foundation, _comp, proto, _prio, ip, port_str, "typ", "host" | rest] ->
            if String.upcase(proto) == "TCP" and passive_candidate?(rest) do
              case Integer.parse(port_str) do
                {port, ""} when port > 0 and port <= 65_535 -> {:ok, {ip, port}}
                _ -> nil
              end
            end

          _ ->
            nil
        end
      end
    end)
  end

  defp passive_candidate?(["tcptype", "passive" | _]), do: true
  defp passive_candidate?([_ | rest]), do: passive_candidate?(rest)
  defp passive_candidate?([]), do: false

  defp find_audio_slot(lines) do
    audio_lines =
      lines
      |> Enum.chunk_while(
        nil,
        fn line, acc ->
          cond do
            String.starts_with?(line, "m=audio ") ->
              {:cont, [line]}

            String.starts_with?(line, "m=") and is_list(acc) ->
              {:halt, Enum.reverse(acc)}

            is_list(acc) ->
              {:cont, [line | acc]}

            true ->
              {:cont, nil}
          end
        end,
        fn
          nil -> {:cont, nil}
          acc -> {:cont, Enum.reverse(acc), nil}
        end
      )
      |> Enum.find(&is_list/1)

    case audio_lines do
      nil ->
        {:error, :missing_audio_section}

      section ->
        pt =
          Enum.find_value(section, fn line ->
            with true <- String.starts_with?(line, "a=rtpmap:"),
                 [pt_str, codec | _] <-
                   line |> String.trim_leading("a=rtpmap:") |> String.split(" ", trim: true),
                 true <- String.downcase(codec) == "opus/48000/2",
                 {n, ""} <- Integer.parse(pt_str) do
              n
            else
              _ -> nil
            end
          end)

        ssrc =
          Enum.find_value(section, fn line ->
            with true <- String.starts_with?(line, "a=ssrc:"),
                 [ssrc_str | _] <-
                   line |> String.trim_leading("a=ssrc:") |> String.split(" ", trim: true),
                 {n, ""} <- Integer.parse(ssrc_str) do
              n
            else
              _ -> nil
            end
          end)

        if is_integer(pt), do: {:ok, {pt, ssrc}}, else: {:error, :missing_opus_pt}
    end
  end

  defp stun_attr(type, value) do
    bin = IO.iodata_to_binary(value)
    len = byte_size(bin)
    pad = rem(4 - rem(len, 4), 4)
    <<type::16, len::16, bin::binary, 0::size(pad * 8)>>
  end

  defp sign_stun_message(kind, tx_id, attrs, pwd) do
    pre_mi =
      <<kind::16, byte_size(attrs) + 24::16, @magic_cookie::32, tx_id::binary, attrs::binary>>

    mac = :crypto.mac(:hmac, :sha, pwd, pre_mi)
    with_mi_attrs = <<attrs::binary, @stun_attr_message_integrity::16, 20::16, mac::binary>>

    pre_fp =
      <<kind::16, byte_size(with_mi_attrs) + 8::16, @magic_cookie::32, tx_id::binary,
        with_mi_attrs::binary>>

    <<pre_fp::binary, @stun_attr_fingerprint::16, 4::16, stun_fingerprint(pre_fp)::32>>
  end

  defp stun_fingerprint(msg), do: Bitwise.bxor(:erlang.crc32(msg), @fingerprint_xor)

  defp xor_ip_address({a, b, c, d}, _tx_id) do
    <<ip32::32>> = <<a, b, c, d>>
    {1, <<Bitwise.bxor(ip32, @magic_cookie)::32>>}
  end

  defp xor_ip_address({a, b, c, d, e, f, g, h}, tx_id) do
    <<ip_hi::32, ip_lo::96>> = <<a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16>>
    <<tx_hi::96>> = tx_id
    {2, <<Bitwise.bxor(ip_hi, @magic_cookie)::32, Bitwise.bxor(ip_lo, tx_hi)::96>>}
  end

  defp parse_xor_mapped_addr(attrs, tx_id) do
    case find_stun_attr(attrs, @stun_attr_xor_mapped_address) do
      <<0, 1, x_port::16, x_ip::32>> ->
        <<a, b, c, d>> = <<Bitwise.bxor(x_ip, @magic_cookie)::32>>
        %{ip: {a, b, c, d}, port: Bitwise.bxor(x_port, 0x2112)}

      <<0, 2, x_port::16, x_hi::32, x_lo::96>> ->
        <<tx_hi::96>> = tx_id

        <<a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16>> =
          <<Bitwise.bxor(x_hi, @magic_cookie)::32, Bitwise.bxor(x_lo, tx_hi)::96>>

        %{ip: {a, b, c, d, e, f, g, h}, port: Bitwise.bxor(x_port, 0x2112)}

      _ ->
        %{ip: nil, port: nil}
    end
  end

  defp find_stun_attr(<<type::16, len::16, val::binary-size(len), rest::binary>>, target) do
    if type == target do
      val
    else
      pad = rem(4 - rem(len, 4), 4)

      case rest do
        <<_::binary-size(^pad), tail::binary>> -> find_stun_attr(tail, target)
        _ -> nil
      end
    end
  end

  defp find_stun_attr(_rest, _target), do: nil

  defp random_token(min_bytes) do
    SystemsRuntime.Proc.random_bytes(min_bytes)
    |> Base.url_encode64(padding: false)
  end

  defp random_uint64 do
    <<val::64>> = SystemsRuntime.Proc.random_bytes(8)
    val
  end

  defp safe_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_reason({tag, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp safe_reason(_), do: "error"
end
