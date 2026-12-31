defmodule SalixLlm.AudioChunker do
  import Bitwise

  require SystemsClock

  @moduledoc false

  @segment_seconds 300
  @max_chunks 48
  # The source is streamed to a temporary file and re-encoded into 16 kHz mono
  # MP3 chunks, so its size only bounds disk and copy time; the duration limit
  # (`@segment_seconds * @max_chunks`, four hours) bounds the work. 256 MiB
  # holds four hours of desktop M4A (about 50 kbps) and an 86-minute 16-bit
  # 48 kHz mono WAV. At 30 MiB an 86-minute desktop meeting (30.3 MiB) failed.
  @max_audio_bytes 256 * 1024 * 1024
  @timeout_ms 300_000
  @probe_timeout_ms 30_000
  @stderr_limit 8_192
  @duration_boundary_tolerance_seconds 0.1
  @chunk_sample_rate_hz 16_000
  @minimum_mp3_playable_sample_count 47
  @sample_count_tolerance_per_chunk 1
  @sample_probe_remainder_limit 64
  @silk_sample_rate_hz 24_000
  @silk_max_packet_bytes 1_024
  @silk_packets_per_second 50
  @opus_raw_tag "#!OPUS_RAW_V1"
  @opus_raw_header_bytes 16
  @opus_sample_rate_hz 48_000
  # 48 frames of 1,275 bytes (RFC 6716) fit, and a packet below 255 * 255
  # bytes fits the 255 lacing values of one Ogg page.
  @opus_raw_max_packet_bytes 65_024
  @ogg_crc_table (for byte <- 0..255 do
                    Enum.reduce(1..8, byte <<< 24, fn _bit, crc ->
                      if (crc &&& 0x8000_0000) == 0,
                        do: crc <<< 1 &&& 0xFFFF_FFFF,
                        else: bxor(crc <<< 1 &&& 0xFFFF_FFFF, 0x04C1_1DB7)
                    end)
                  end)
                 |> List.to_tuple()
  # With `voice: true`, speech is told from silence as live meeting ASR does
  # (`SalixMeetNative.ASR.Segmenter`): a 40 ms frame is voiced when its mean
  # absolute amplitude reaches 180. A chunk then ends at the quietest whole
  # second of its last fifth (at most a minute), so a cut falls in a pause,
  # not in a word. Each chunk also reports `adaptive_voiced_seconds` using a
  # noise-floor-bounded envelope threshold (down to `@min_voice_mean_amplitude`)
  # so quiet recordings do not trip `:asr_words_exceed_audio` while skip,
  # dictation and `speech_end_seconds` checks keep the strict 180 threshold.
  @voice_frame_samples 640
  @voice_mean_amplitude 180
  @min_voice_mean_amplitude 40
  @adaptive_voice_min_p95 80
  @voice_frames_per_second div(@chunk_sample_rate_hz, @voice_frame_samples)
  @cut_window_seconds 60
  # How far either side of a candidate cut its quiet is counted.
  @cut_quiet_reach_frames 50

  @type chunk :: %{
          required(:index) => non_neg_integer(),
          required(:offset_seconds) => non_neg_integer(),
          required(:path) => String.t(),
          required(:format) => String.t(),
          required(:source_duration_seconds) => pos_integer(),
          optional(:voiced_seconds) => float(),
          optional(:adaptive_voiced_seconds) => float(),
          optional(:speech_end_seconds) => float()
        }

  @doc "The largest source file, in bytes, that a transcription accepts."
  @spec max_audio_bytes() :: pos_integer()
  def max_audio_bytes, do: @max_audio_bytes

  @doc "Reject audio whose decoded sample count exceeds a strict duration limit."
  def validate_duration(path, max_seconds) when is_binary(path) and max_seconds > 0 do
    with {:ok, ffprobe} <-
           available_executable(System.find_executable("ffprobe"), :ffprobe_unavailable),
         {:ok, source} <-
           probe_decoded_source_audio(ffprobe, path, @probe_timeout_ms, max_seconds) do
      if source.duration_seconds <= max_seconds,
        do: :ok,
        else: {:error, {:asr_audio_too_long, ceil(source.duration_seconds), max_seconds}}
    end
  end

  @spec with_mp3_chunks(binary(), String.t(), ([chunk()] -> term()), keyword()) :: term()
  def with_mp3_chunks(audio, source_filename, callback, opts \\ [])
      when is_binary(audio) and is_binary(source_filename) and is_function(callback, 1) do
    max_audio_bytes = bounded_max_audio_bytes(opts[:max_audio_bytes])

    cond do
      audio == "" ->
        {:error, :asr_audio_empty}

      byte_size(audio) > max_audio_bytes ->
        {:error, :asr_audio_too_large}

      true ->
        do_with_mp3_chunks({:binary, audio}, source_filename, callback, opts)
    end
  end

  @spec with_mp3_chunks_stream(
          Enumerable.t(),
          non_neg_integer(),
          String.t(),
          ([chunk()] -> term()),
          keyword()
        ) :: term()
  def with_mp3_chunks_stream(stream, source_size, source_filename, callback, opts \\ [])
      when is_integer(source_size) and is_binary(source_filename) and is_function(callback, 1) do
    max_audio_bytes = bounded_max_audio_bytes(opts[:max_audio_bytes])

    cond do
      source_size == 0 ->
        {:error, :asr_audio_empty}

      source_size < 0 ->
        {:error, :asr_audio_size_invalid}

      source_size > max_audio_bytes ->
        {:error, :asr_audio_too_large}

      true ->
        do_with_mp3_chunks(
          {:stream, stream, source_size},
          source_filename,
          callback,
          opts
        )
    end
  end

  defp do_with_mp3_chunks(audio_source, source_filename, callback, opts) do
    segment_seconds = positive_integer(opts[:segment_seconds], @segment_seconds)
    max_chunks = positive_integer(opts[:max_chunks], @max_chunks)
    max_audio_bytes = bounded_max_audio_bytes(opts[:max_audio_bytes])
    default_max_duration = segment_seconds * max_chunks
    explicit_max_duration = positive_integer_or_nil(opts[:max_duration_seconds])

    limits = %{
      max_audio_bytes: max_audio_bytes,
      max_duration_seconds:
        if(explicit_max_duration,
          do: min(explicit_max_duration, default_max_duration),
          else: default_max_duration
        ),
      early_stop_max_seconds:
        if(explicit_max_duration,
          do: min(explicit_max_duration, default_max_duration),
          else: nil
        )
    }

    timeout_ms = positive_integer(opts[:timeout_ms], @timeout_ms)
    deadline_ms = opts[:deadline_ms]
    voice? = opts[:voice] == true
    ffmpeg = opts[:ffmpeg] || System.find_executable("ffmpeg")
    ffprobe = opts[:ffprobe] || System.find_executable("ffprobe")
    silk_decoder = opts[:silk_decoder] || System.find_executable("silk-v3-decoder")

    with {:ok, ffmpeg} <- available_executable(ffmpeg, :ffmpeg_unavailable),
         {:ok, ffprobe} <- available_executable(ffprobe, :ffprobe_unavailable),
         {:ok, dir} <- make_temp_dir(),
         result <-
           transcode_in_temp(
             ffmpeg,
             ffprobe,
             silk_decoder,
             dir,
             audio_source,
             source_filename,
             callback,
             segment_seconds,
             max_chunks,
             limits,
             timeout_ms,
             deadline_ms,
             voice?
           ) do
      result
    else
      {:error, _} = error -> error
    end
  end

  defp transcode_in_temp(
         ffmpeg,
         ffprobe,
         silk_decoder,
         dir,
         audio_source,
         source_filename,
         callback,
         segment_seconds,
         max_chunks,
         limits,
         timeout_ms,
         deadline_ms,
         voice?
       ) do
    try do
      input = Path.join(dir, "source" <> safe_extension(source_filename))
      max_duration_seconds = limits.max_duration_seconds

      with {:ok, input_timeout_ms} <- phase_timeout(timeout_ms, deadline_ms),
           :ok <-
             write_audio_input_bounded(
               input,
               audio_source,
               input_timeout_ms,
               limits.max_audio_bytes
             ),
           {:ok, decode_timeout_ms} <- phase_timeout(timeout_ms, deadline_ms),
           {:ok, input} <-
             decode_silk(silk_decoder, input, dir, max_duration_seconds, decode_timeout_ms),
           {:ok, input} <- wrap_opus_raw(input, dir, max_duration_seconds),
           {:ok, probe_timeout_ms} <- phase_timeout(timeout_ms, deadline_ms),
           {:ok, source_audio} <-
             probe_decoded_source_audio(
               ffprobe,
               input,
               probe_timeout_ms,
               limits.early_stop_max_seconds
             ),
           duration_seconds = source_audio.duration_seconds,
           :ok <- enforce_duration_limit(duration_seconds, max_duration_seconds),
           {:ok, chunk_input, chunk_plan} <-
             plan_chunks(
               voice?,
               ffmpeg,
               input,
               dir,
               segment_seconds,
               max_chunks,
               source_audio.target_sample_count,
               timeout_ms,
               deadline_ms
             ),
           :ok <- validate_planned_chunk_count(chunk_plan, max_chunks),
           :ok <-
             transcode_chunks(
               ffmpeg,
               chunk_input,
               dir,
               chunk_plan,
               timeout_ms,
               deadline_ms
             ),
           {:ok, chunks} <-
             collect_chunks(
               ffprobe,
               dir,
               max_chunks,
               duration_seconds,
               chunk_plan,
               timeout_ms,
               deadline_ms
             ) do
        callback.(chunks)
      end
    after
      _ = File.rm_rf(dir)
    end
  end

  defp write_audio_input_bounded(input, audio_source, timeout_ms, max_audio_bytes) do
    task =
      SystemsRuntime.Task.async(fn -> write_audio_input(input, audio_source, max_audio_bytes) end)

    case SystemsClock.yield(task, timeout_ms) do
      {:ok, result} ->
        result

      {:exit, reason} ->
        {:error, {:asr_audio_stream_exit, reason}}

      nil ->
        _ = SystemsRuntime.Task.shutdown(task, :brutal_kill)
        {:error, :asr_batch_timeout}
    end
  end

  defp write_audio_input(input, {:binary, audio}, _max_audio_bytes),
    do: File.write(input, audio, [:binary])

  defp write_audio_input(input, {:stream, stream, expected_size}, max_audio_bytes) do
    case File.open(input, [:write, :binary]) do
      {:ok, device} ->
        try do
          stream
          |> Enum.reduce_while({:ok, 0}, fn
            chunk, {:ok, received} when is_binary(chunk) ->
              next = received + byte_size(chunk)

              cond do
                next > max_audio_bytes ->
                  {:halt, {:error, :asr_audio_too_large}}

                next > expected_size ->
                  {:halt, {:error, :asr_audio_size_mismatch}}

                true ->
                  :ok = IO.binwrite(device, chunk)
                  {:cont, {:ok, next}}
              end

            _chunk, _acc ->
              {:halt, {:error, :asr_audio_stream_invalid}}
          end)
          |> case do
            {:ok, ^expected_size} -> :ok
            {:ok, _received} -> {:error, :asr_audio_size_mismatch}
            {:error, _reason} = error -> error
          end
        rescue
          _exception -> {:error, :asr_audio_stream_failed}
        catch
          _kind, _reason -> {:error, :asr_audio_stream_failed}
        after
          File.close(device)
        end

      {:error, reason} ->
        {:error, {:asr_audio_write_failed, reason}}
    end
  end

  # WeChat and QQ record voice messages as SILK v3, which ffmpeg cannot decode.
  # kn007/silk-v3-decoder turns one into raw 24 kHz mono PCM, which gets a WAV
  # header here so the rest of the pipeline reads it like any other source.
  # The decoder skips one byte before the "#!SILK_V3" header (WeChat's 0x02),
  # so a plain file such as QQ's gets that byte in front. It copies its paths
  # into 150-byte buffers, so it runs in `dir` with short relative names, and
  # it reports errors on stdout with exit status 0, so no output is a failure.
  # It is only ever given a stream rebuilt here (see `silk_packets/5`).
  defp decode_silk(decoder, input, dir, max_duration_seconds, timeout_ms) do
    pcm = Path.join(dir, "pcm")

    with {:ok, silk} <- silk_payload(input, max_duration_seconds),
         {:ok, decoder} <- available_executable(decoder, :silk_decoder_unavailable),
         :ok <- File.write(Path.join(dir, "silk"), silk, [:binary]),
         {:ok, output} <- run_silk_decoder(decoder, dir, timeout_ms),
         {:ok, size} <- decoded_silk_size(pcm, output, max_duration_seconds) do
      write_silk_wav(pcm, Path.join(dir, "silk.wav"), size)
    else
      :not_silk -> {:ok, input}
      {:error, _} = error -> error
    end
  end

  defp silk_payload(input, max_duration_seconds) do
    case File.open(input, [:read, :binary], &IO.binread(&1, 10)) do
      {:ok, <<"#!SILK_V3", _::binary>>} -> silk_file(input, 9, max_duration_seconds)
      {:ok, <<_, "#!SILK_V3">>} -> silk_file(input, 10, max_duration_seconds)
      _ -> :not_silk
    end
  end

  defp silk_file(input, header_size, max_duration_seconds) do
    max_packets = max_duration_seconds * @silk_packets_per_second

    with {:ok, <<_::binary-size(^header_size), packets::binary>>} <- File.read(input),
         {:ok, packets} <- silk_packets(packets, [], 0, max_packets, max_duration_seconds) do
      {:ok, [2, "#!SILK_V3" | packets]}
    else
      {:error, _} = error -> error
    end
  end

  # A SILK stream is packets of a little-endian int16 length and that many
  # bytes. The decoder reads each length into a fixed 15,360-byte stack buffer
  # unchecked (three packets at a time), while the SDK decodes at most 1,024
  # bytes (MAX_ARITHM_BYTES) a packet, however many frames it holds. So the
  # stream is rebuilt from the packets before its end, a truncated packet or a
  # negative length (WeChat's end marker), and a longer packet refuses the
  # file. Every packet decodes to at least one 20 ms frame, which bounds their
  # number by the longest audio taken.
  defp silk_packets(_rest, _acc, count, max_packets, max_duration_seconds)
       when count > max_packets,
       do:
         {:error,
          {:asr_audio_too_long, ceil(count / @silk_packets_per_second), max_duration_seconds}}

  defp silk_packets(<<length::little-signed-16, rest::binary>>, acc, count, max, max_seconds)
       when length in 0..@silk_max_packet_bytes and byte_size(rest) >= length do
    <<packet::binary-size(^length), rest::binary>> = rest
    silk_packets(rest, [packet, <<length::little-16>> | acc], count + 1, max, max_seconds)
  end

  defp silk_packets(<<length::little-signed-16, _::binary>>, _acc, _count, _max, _max_seconds)
       when length > @silk_max_packet_bytes,
       do: {:error, :silk_packet_too_large}

  defp silk_packets(_end, [], _count, _max, _max_seconds), do: {:error, :silk_no_packets}
  defp silk_packets(_end, acc, _count, _max, _max_seconds), do: {:ok, Enum.reverse(acc)}

  defp run_silk_decoder(decoder, dir, timeout_ms) do
    args = ["silk", "pcm", "-Fs_API", Integer.to_string(@silk_sample_rate_hz), "-quiet"]

    case run_executable(decoder, args, timeout_ms, cd: dir) do
      {:ok, output} -> {:ok, output}
      {:error, :timeout} -> {:error, :silk_decode_timeout}
      {:error, {:exit_status, status, output}} -> {:error, {:silk_decode_failed, status, output}}
      {:error, {:start_failed, reason}} -> {:error, {:silk_decoder_start_failed, reason}}
    end
  end

  # The decoded PCM stays on disk: it is far larger than the SILK it came from.
  defp decoded_silk_size(pcm, output, max_duration_seconds) do
    max_bytes = max_duration_seconds * @silk_sample_rate_hz * 2

    case File.stat(pcm) do
      {:ok, %{size: size}} when size > max_bytes ->
        {:error,
         {:asr_audio_too_long, ceil(size / (@silk_sample_rate_hz * 2)), max_duration_seconds}}

      {:ok, %{size: size}} when size > 0 ->
        {:ok, size}

      _ ->
        {:error, {:silk_decode_failed, 0, output}}
    end
  end

  defp write_silk_wav(pcm, wav, size) do
    with {:ok, device} <- File.open(wav, [:write, :binary]) do
      try do
        with :ok <- IO.binwrite(device, wav_header(size)),
             {:ok, ^size} <- :file.copy(pcm, device) do
          {:ok, wav}
        end
      after
        File.close(device)
      end
    end
    |> case do
      {:ok, wav} -> {:ok, wav}
      {:error, reason} -> {:error, {:asr_audio_write_failed, reason}}
      _ -> {:error, {:asr_audio_write_failed, :short_copy}}
    end
  end

  defp wav_header(data_size) do
    <<"RIFF", data_size + 36::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
      @silk_sample_rate_hz::little-32, @silk_sample_rate_hz * 2::little-32, 2::little-16,
      16::little-16, "data", data_size::little-32>>
  end

  # WeChat also sends voice as "#!OPUS_RAW_V1", whatever `encode_type` it
  # declares: the tag, three more bytes (02 01 00), then Opus packets of a
  # little-endian uint16 length and that many bytes. ffmpeg decodes Opus but
  # has no demuxer for this framing, so the packets go into an Ogg Opus
  # stream (RFC 7845), one packet a page. No library in the release writes
  # Ogg pages from packets, and a page is one header and a CRC. As with SILK,
  # the stream ends at a zero length or a truncated packet, and its duration,
  # read from each packet's TOC byte, is bounded before ffmpeg sees it.
  defp wrap_opus_raw(input, dir, max_duration_seconds) do
    ogg = Path.join(dir, "opus.ogg")

    with {:ok, @opus_raw_tag} <- File.open(input, [:read, :binary], &IO.binread(&1, 13)),
         {:ok, <<_::binary-size(@opus_raw_header_bytes), packets::binary>>} <- File.read(input),
         {:ok, [first | _] = packets} <- opus_raw_packets(packets, [], 0, max_duration_seconds),
         :ok <- File.write(ogg, ogg_opus(packets, opus_channels(first)), [:binary]) do
      {:ok, ogg}
    else
      {:ok, <<@opus_raw_tag, _::binary>>} -> {:error, :opus_raw_no_packets}
      {:ok, _not_opus_raw} -> {:ok, input}
      {:error, {:asr_audio_too_long, _, _}} = error -> error
      {:error, :opus_raw_invalid_packet} = error -> error
      {:error, :opus_raw_packet_too_large} = error -> error
      {:error, :opus_raw_no_packets} = error -> error
      {:error, reason} -> {:error, {:asr_audio_write_failed, reason}}
    end
  end

  defp opus_raw_packets(_rest, _acc, samples, max_seconds)
       when samples > max_seconds * @opus_sample_rate_hz,
       do: {:error, {:asr_audio_too_long, ceil(samples / @opus_sample_rate_hz), max_seconds}}

  defp opus_raw_packets(<<length::little-16, rest::binary>>, acc, samples, max_seconds)
       when length in 1..@opus_raw_max_packet_bytes and byte_size(rest) >= length do
    <<packet::binary-size(^length), rest::binary>> = rest

    case opus_packet_samples(packet) do
      {:ok, packet_samples} ->
        granule = samples + packet_samples
        opus_raw_packets(rest, [{packet, granule} | acc], granule, max_seconds)

      :error ->
        {:error, :opus_raw_invalid_packet}
    end
  end

  defp opus_raw_packets(<<length::little-16, _::binary>>, _acc, _samples, _max)
       when length > @opus_raw_max_packet_bytes,
       do: {:error, :opus_raw_packet_too_large}

  defp opus_raw_packets(_end, [], _samples, _max), do: {:error, :opus_raw_no_packets}
  defp opus_raw_packets(_end, acc, _samples, _max), do: {:ok, Enum.reverse(acc)}

  # RFC 6716 section 3.1: the TOC byte gives the frame size and how many
  # frames the packet holds; a packet holds at most 120 ms.
  defp opus_packet_samples(<<config::5, _stereo::1, code::2, rest::binary>>) do
    frame = opus_frame_samples(config)

    frames =
      case {code, rest} do
        {0, _} -> 1
        {code, _} when code in [1, 2] -> 2
        {3, <<_vbr::1, _padding::1, count::6, _::binary>>} -> count
        _ -> 0
      end

    if frames > 0 and frames * frame <= 5_760, do: {:ok, frames * frame}, else: :error
  end

  defp opus_packet_samples(_packet), do: :error

  defp opus_frame_samples(config) when config < 12,
    do: elem({480, 960, 1_920, 2_880}, rem(config, 4))

  defp opus_frame_samples(config) when config < 16, do: elem({480, 960}, rem(config, 2))
  defp opus_frame_samples(config), do: elem({120, 240, 480, 960}, rem(config, 4))

  defp opus_channels({<<_config::5, 1::1, _code::2, _::binary>>, _granule}), do: 2
  defp opus_channels(_packet), do: 1

  defp ogg_opus(packets, channels) do
    head =
      <<"OpusHead", 1, channels, 0::little-16, @opus_sample_rate_hz::little-32, 0::little-16, 0>>

    last = length(packets) - 1

    pages =
      packets
      |> Enum.with_index()
      |> Enum.map(fn {{packet, granule}, index} ->
        ogg_page(packet, granule, index + 2, if(index == last, do: 4, else: 0))
      end)

    [
      ogg_page(head, 0, 0, 2),
      ogg_page(<<"OpusTags", 0::little-32, 0::little-32>>, 0, 1, 0) | pages
    ]
  end

  defp ogg_page(packet, granule, sequence, flags) do
    size = byte_size(packet)
    lacing = :binary.copy(<<255>>, div(size, 255)) <> <<rem(size, 255)>>

    header = fn crc ->
      <<"OggS", 0, flags, granule::little-signed-64, 1::little-32, sequence::little-32,
        crc::little-32, byte_size(lacing), lacing::binary>>
    end

    crc = packet |> ogg_crc(ogg_crc(header.(0), 0))
    [header.(crc), packet]
  end

  defp ogg_crc(data, crc) do
    for <<byte <- data>>, reduce: crc do
      crc -> bxor(crc <<< 8 &&& 0xFFFF_FFFF, elem(@ogg_crc_table, bxor(crc >>> 24, byte)))
    end
  end

  # Decode and resample once, then trim on the normalized PCM sample grid. Input
  # seeking each compressed slice independently loses samples at some Vorbis
  # boundaries on FFmpeg 6.1. One filter graph preserves the source sequence,
  # while encoding each mapped output independently keeps every MP3 decodable.
  defp transcode_chunks(
         ffmpeg,
         input,
         dir,
         chunk_plan,
         timeout_ms,
         deadline_ms
       ) do
    with {:ok, ffmpeg_timeout_ms} <- phase_timeout(timeout_ms, deadline_ms),
         {:ok, _output} <-
           run_ffmpeg(
             ffmpeg,
             [
               "-hide_banner",
               "-loglevel",
               "error",
               "-nostdin",
               "-y"
             ] ++
               input_args(input) ++
               [
                 "-filter_complex",
                 chunk_filter_graph(chunk_plan)
               ] ++ chunk_output_args(dir, chunk_plan),
             ffmpeg_timeout_ms
           ) do
      :ok
    end
  end

  defp input_args({:pcm, path}),
    do: ["-f", "s16le", "-ar", "#{@chunk_sample_rate_hz}", "-ac", "1", "-i", path]

  defp input_args(path), do: ["-i", path]

  defp plan_chunks(false, _ffmpeg, input, _dir, segment_seconds, _max, samples, _t, _d),
    do: {:ok, input, chunk_sample_plan(segment_seconds, samples)}

  # The source decoded once to 16 kHz mono PCM; its frames say where speech
  # is, and the chunks are cut from the same samples. When cutting at pauses
  # would take more chunks than allowed, the chunks are cut every
  # `segment_seconds` instead.
  defp plan_chunks(
         true,
         ffmpeg,
         input,
         dir,
         segment_seconds,
         max_chunks,
         _samples,
         timeout,
         deadline
       ) do
    pcm = Path.join(dir, "source.pcm")

    with {:ok, ffmpeg_timeout_ms} <- phase_timeout(timeout, deadline),
         {:ok, _output} <-
           run_ffmpeg(
             ffmpeg,
             [
               "-hide_banner",
               "-loglevel",
               "error",
               "-nostdin",
               "-y",
               "-i",
               input,
               "-map",
               "0:a:0",
               "-af",
               "aformat=channel_layouts=mono,aresample=#{@chunk_sample_rate_hz}",
               "-f",
               "s16le",
               "-c:a",
               "pcm_s16le",
               pcm
             ],
             ffmpeg_timeout_ms
           ),
         {:ok, %{size: size}} when size >= 2 <- File.stat(pcm) do
      samples = div(size, 2)
      amplitudes = frame_amplitudes(pcm)
      voiced = voiced_tuple(amplitudes, @voice_mean_amplitude)
      paused = voice_sample_plan(segment_seconds, samples, voiced, amplitudes)

      plan =
        if length(paused) <= max_chunks,
          do: paused,
          else:
            segment_seconds
            |> chunk_sample_plan(samples)
            |> Enum.map(&with_voice(&1, amplitudes))

      {:ok, {:pcm, pcm}, plan}
    else
      {:ok, %{}} -> {:error, :ffmpeg_no_audio_chunks}
      {:error, _reason} = error -> error
    end
  end

  # Mean absolute amplitude of each whole 40 ms frame, in order, as a tuple.
  defp frame_amplitudes(pcm) do
    pcm
    |> File.stream!(@voice_frame_samples * 2 * 256)
    |> Enum.reduce({[], ""}, fn block, {acc, rest} ->
      frame_amplitude_block(rest <> block, acc)
    end)
    |> elem(0)
    |> Enum.reverse()
    |> List.to_tuple()
  end

  defp frame_amplitude_block(<<frame::binary-size(@voice_frame_samples * 2), rest::binary>>, acc),
    do: frame_amplitude_block(rest, [frame_mean_amplitude(frame) | acc])

  defp frame_amplitude_block(rest, acc), do: {acc, rest}

  defp frame_mean_amplitude(frame) do
    sum = for <<sample::little-signed-16 <- frame>>, reduce: 0, do: (sum -> sum + abs(sample))
    div(sum, @voice_frame_samples)
  end

  # Adaptive threshold used only for `adaptive_voiced_seconds` (the recording
  # words-exceed-audio ceiling). Stationary white/pink/brown room noise has
  # `p95 / p10 <= 1.9`, so requiring `p95 >= max(@adaptive_voice_min_p95, 3 * p10)`
  # leaves pure noise at `@voice_mean_amplitude` (180), and `2.2 * p10` sits
  # above 99% of pink and brown noise frames while tracking quiet speech
  # continuously without a cliff at 180.
  defp adaptive_voice_threshold(_amplitudes, first, last) when last <= first,
    do: @voice_mean_amplitude

  defp adaptive_voice_threshold(amplitudes, first, last) do
    sorted =
      first..(last - 1)
      |> Enum.map(&elem(amplitudes, &1))
      |> :lists.sort()
      |> List.to_tuple()

    count = tuple_size(sorted)
    p10 = elem(sorted, div(count * 10, 100))
    p95 = elem(sorted, min(count - 1, div(count * 95, 100)))

    if p95 < @adaptive_voice_min_p95 or p95 < p10 * 3 do
      @voice_mean_amplitude
    else
      floor_cut = div(p10 * 11, 5)
      envelope_cut = div(p95, 8)

      @voice_mean_amplitude
      |> min(max(@min_voice_mean_amplitude, max(floor_cut, envelope_cut)))
    end
  end

  defp voiced_tuple(amplitudes, threshold) do
    case tuple_size(amplitudes) do
      0 -> {}
      count -> for(i <- 0..(count - 1), do: elem(amplitudes, i) >= threshold) |> List.to_tuple()
    end
  end

  defp voice_sample_plan(segment_seconds, total_samples, voiced, amplitudes) do
    total_seconds = div(total_samples, @chunk_sample_rate_hz)

    0
    |> Stream.unfold(fn
      nil ->
        nil

      start when total_seconds - start <= segment_seconds ->
        {{start, nil}, nil}

      start ->
        cut = quiet_cut(start, segment_seconds, voiced)
        {{start, cut}, cut}
    end)
    |> Enum.with_index()
    |> Enum.map(fn {{start, cut}, index} ->
      start_sample = start * @chunk_sample_rate_hz
      last? = cut == nil

      plan = %{
        index: index,
        start_sample: start_sample,
        end_sample:
          if(last?,
            do: total_samples + @sample_count_tolerance_per_chunk,
            else: cut * @chunk_sample_rate_hz
          ),
        expected_sample_count:
          if(last?,
            do: total_samples - start_sample,
            else: (cut - start) * @chunk_sample_rate_hz
          )
      }

      with_voice(plan, amplitudes)
    end)
    |> merge_subframe_tail(total_samples)
  end

  # The whole second in the chunk's last fifth (at most `@cut_window_seconds`)
  # with the most unvoiced frames on both sides of it, the latest of equals;
  # the chunk's full length when no second there is quiet.
  defp quiet_cut(start, segment_seconds, voiced) do
    last = start + segment_seconds
    first = max(start + 1, last - min(@cut_window_seconds, div(segment_seconds, 5)))

    {cut, quiet} =
      last..first//-1
      |> Enum.map(&{&1, quiet_frames(voiced, &1 * @voice_frames_per_second)})
      |> Enum.max_by(&elem(&1, 1), fn -> {last, 0} end)

    if quiet > 0, do: cut, else: last
  end

  defp quiet_frames(voiced, frame) do
    before = count_quiet(voiced, frame - 1, -1, 0)
    after_ = count_quiet(voiced, frame, 1, 0)
    if before == 0 or after_ == 0, do: 0, else: before + after_
  end

  defp count_quiet(_voiced, _frame, _step, @cut_quiet_reach_frames), do: @cut_quiet_reach_frames

  defp count_quiet(voiced, frame, step, n) do
    if frame >= 0 and frame < tuple_size(voiced) and not elem(voiced, frame),
      do: count_quiet(voiced, frame + step, step, n + 1),
      else: n
  end

  # A tail too short for one MP3 frame joins the chunk before it, as in
  # `chunk_sample_plan/2`.
  defp merge_subframe_tail(plan, total_samples) do
    case Enum.split(plan, -2) do
      {head, [previous, %{expected_sample_count: tail}]}
      when tail in 1..(@minimum_mp3_playable_sample_count - 1)//1 ->
        head ++
          [
            %{
              previous
              | end_sample: total_samples + @sample_count_tolerance_per_chunk,
                expected_sample_count: total_samples - previous.start_sample
            }
          ]

      _ ->
        plan
    end
  end

  # How long speech sounds in the chunk, and when its last voiced frame ends,
  # both from the chunk's start. `voiced_seconds` and `speech_end_seconds` use
  # `@voice_mean_amplitude`; `adaptive_voiced_seconds` uses the chunk's
  # noise-floor-bounded envelope threshold for recording word-budget checks.
  defp with_voice(plan, amplitudes) do
    first = div(plan.start_sample, @voice_frame_samples)

    last =
      min(
        div(plan.start_sample + plan.expected_sample_count, @voice_frame_samples),
        tuple_size(amplitudes)
      )

    adaptive_threshold = adaptive_voice_threshold(amplitudes, first, last)

    voiced_in_chunk =
      for frame <- first..(last - 1)//1,
          elem(amplitudes, frame) >= @voice_mean_amplitude,
          do: frame

    adaptive_voiced_count =
      if adaptive_threshold == @voice_mean_amplitude do
        length(voiced_in_chunk)
      else
        Enum.count(first..(last - 1)//1, &(elem(amplitudes, &1) >= adaptive_threshold))
      end

    frame_seconds = @voice_frame_samples / @chunk_sample_rate_hz

    Map.merge(plan, %{
      voiced_seconds: length(voiced_in_chunk) * frame_seconds,
      adaptive_voiced_seconds: adaptive_voiced_count * frame_seconds,
      speech_end_seconds:
        case List.last(voiced_in_chunk) do
          nil -> 0.0
          frame -> (frame + 1 - first) * frame_seconds
        end
    })
  end

  defp chunk_sample_plan(segment_seconds, source_target_sample_count) do
    segment_sample_count = segment_seconds * @chunk_sample_rate_hz
    natural_chunk_count = ceil_div(source_target_sample_count, segment_sample_count)
    tail_sample_count = rem(source_target_sample_count, segment_sample_count)

    # libmp3lame emits at least 47 playable samples at 16 kHz. Merge a shorter
    # real tail into the preceding slice instead of padding or dropping audio.
    merge_subframe_tail? =
      natural_chunk_count > 1 and
        tail_sample_count in 1..(@minimum_mp3_playable_sample_count - 1)

    chunk_count =
      if merge_subframe_tail?, do: natural_chunk_count - 1, else: natural_chunk_count

    Enum.map(0..(chunk_count - 1), fn index ->
      start_sample = index * segment_sample_count
      last? = index == chunk_count - 1

      end_sample =
        if last?,
          do: source_target_sample_count + @sample_count_tolerance_per_chunk,
          else: start_sample + segment_sample_count

      expected_sample_count =
        if last?,
          do: source_target_sample_count - start_sample,
          else: segment_sample_count

      %{
        index: index,
        start_sample: start_sample,
        end_sample: end_sample,
        expected_sample_count: expected_sample_count
      }
    end)
  end

  defp chunk_filter_graph(chunk_plan) do
    split_outputs = Enum.map_join(chunk_plan, "", fn chunk -> "[slice#{chunk.index}]" end)

    trims =
      Enum.map_join(chunk_plan, ";", fn chunk ->
        "[slice#{chunk.index}]atrim=start_sample=#{chunk.start_sample}:" <>
          "end_sample=#{chunk.end_sample},asetpts=N/SR/TB[chunk#{chunk.index}]"
      end)

    "[0:a:0]aformat=channel_layouts=mono,aresample=#{@chunk_sample_rate_hz}," <>
      "asetpts=N/SR/TB,asplit=#{length(chunk_plan)}#{split_outputs};#{trims}"
  end

  defp chunk_output_args(dir, chunk_plan) do
    Enum.flat_map(chunk_plan, fn chunk ->
      output =
        Path.join(
          dir,
          "chunk-#{String.pad_leading(Integer.to_string(chunk.index), 5, "0")}.mp3"
        )

      [
        "-map",
        "[chunk#{chunk.index}]",
        "-vn",
        "-c:a",
        "libmp3lame",
        "-b:a",
        "32k",
        output
      ]
    end)
  end

  defp collect_chunks(
         ffprobe,
         dir,
         max_chunks,
         duration_seconds,
         chunk_plan,
         timeout_ms,
         deadline_ms
       ) do
    paths = Path.wildcard(Path.join(dir, "chunk-*.mp3"))

    with {:ok, indexed} <- require_indexed_chunks(paths),
         {:ok, probed} <-
           probe_chunks(ffprobe, indexed, timeout_ms, deadline_ms),
         probed = drop_encoder_padding_tail(probed, chunk_plan, duration_seconds),
         :ok <- validate_decodable_chunks(probed),
         :ok <- validate_chunk_sample_coverage(probed, chunk_plan),
         indexed = Enum.map(probed, fn {index, path, _probe} -> {index, path} end),
         :ok <- validate_chunk_count(indexed, max_chunks),
         :ok <- validate_chunk_integrity(indexed) do
      plans = Map.new(chunk_plan, &{&1.index, &1})

      {:ok,
       Enum.map(indexed, fn {index, path} ->
         plan = Map.fetch!(plans, index)

         Map.merge(
           %{
             index: index,
             offset_seconds: div(plan.start_sample, @chunk_sample_rate_hz),
             path: path,
             format: "mp3",
             source_duration_seconds: rounded_duration_seconds(duration_seconds)
           },
           Map.take(plan, [:voiced_seconds, :adaptive_voiced_seconds, :speech_end_seconds])
         )
       end)}
    end
  end

  defp require_indexed_chunks([]), do: {:error, :ffmpeg_no_audio_chunks}
  defp require_indexed_chunks(paths), do: index_chunks(paths)

  defp probe_chunks(ffprobe, indexed, timeout_ms, deadline_ms) do
    Enum.reduce_while(indexed, {:ok, []}, fn {index, path}, {:ok, acc} ->
      with {:ok, probe_timeout_ms} <- phase_timeout(timeout_ms, deadline_ms) do
        case probe_decoded_sample_count(ffprobe, path, probe_timeout_ms) do
          {:ok, sample_count} ->
            {:cont, {:ok, [{index, path, {:ok, sample_count}} | acc]}}

          {:error, :ffprobe_invalid_duration} = error ->
            {:cont, {:ok, [{index, path, error} | acc]}}

          {:error, {:ffprobe_failed, _status, _output}} = error ->
            {:cont, {:ok, [{index, path, error} | acc]}}

          {:error, _reason} = error ->
            {:halt, error}
        end
      else
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, probed} -> {:ok, Enum.reverse(probed)}
      error -> error
    end
  end

  # libmp3lame can emit a tiny undecodable padding-only segment when decoded
  # audio ends on a segment boundary. Drop only trailing invalid segments whose
  # offset is within encoder-padding tolerance of the probed source end. An
  # invalid middle or materially early final segment remains a hard failure.
  defp drop_encoder_padding_tail(probed, chunk_plan, duration_seconds) do
    starts = Map.new(chunk_plan, &{&1.index, &1.start_sample / @chunk_sample_rate_hz})

    case List.last(probed) do
      {index, _path, {:error, _reason}} ->
        if Map.get(starts, index, :infinity) >=
             duration_seconds - @duration_boundary_tolerance_seconds do
          probed
          |> Enum.drop(-1)
          |> drop_encoder_padding_tail(chunk_plan, duration_seconds)
        else
          probed
        end

      _ ->
        probed
    end
  end

  defp validate_decodable_chunks(probed) do
    if probed != [] and
         Enum.all?(probed, fn {_index, _path, probe} -> match?({:ok, _}, probe) end),
       do: :ok,
       else: {:error, :ffmpeg_incomplete_chunks}
  end

  # A successful ffmpeg exit and decodable files do not prove that every source
  # slice survived. Compare playable PCM samples, not padded MP3 durations. The
  # per-slice and total bounds reject missing or excess decoded samples; the
  # real-noise seam regression separately guards sample-grid alignment.
  defp validate_chunk_sample_coverage(probed, chunk_plan) do
    probes_by_index = Map.new(probed, fn {index, _path, probe} -> {index, probe} end)

    samples_cover_required_slices? =
      Enum.all?(chunk_plan, fn chunk ->
        case Map.get(probes_by_index, chunk.index) do
          {:ok, chunk_sample_count} ->
            abs(chunk_sample_count - chunk.expected_sample_count) <=
              @sample_count_tolerance_per_chunk

          _other ->
            false
        end
      end)

    decoded_sample_count =
      Enum.sum(for {_index, _path, {:ok, sample_count}} <- probed, do: sample_count)

    source_target_sample_count = Enum.sum(Enum.map(chunk_plan, & &1.expected_sample_count))
    total_tolerance = length(chunk_plan) * @sample_count_tolerance_per_chunk

    if length(probed) == length(chunk_plan) and samples_cover_required_slices? and
         abs(decoded_sample_count - source_target_sample_count) <= total_tolerance,
       do: :ok,
       else: {:error, :ffmpeg_incomplete_chunks}
  end

  defp validate_chunk_count([], _max_chunks), do: {:error, :ffmpeg_no_audio_chunks}

  defp validate_chunk_count(indexed, max_chunks) when length(indexed) > max_chunks,
    do: {:error, {:asr_too_many_chunks, length(indexed)}}

  defp validate_chunk_count(_indexed, _max_chunks), do: :ok

  defp validate_planned_chunk_count(chunk_plan, max_chunks) when length(chunk_plan) > max_chunks,
    do: {:error, {:asr_too_many_chunks, length(chunk_plan)}}

  defp validate_planned_chunk_count(_chunk_plan, _max_chunks), do: :ok

  defp validate_chunk_integrity(indexed) do
    indexes = Enum.map(indexed, &elem(&1, 0))

    if indexes == Enum.to_list(0..(length(indexed) - 1)) and
         Enum.all?(indexed, fn {_index, path} -> nonempty_file?(path) end) do
      :ok
    else
      {:error, :ffmpeg_incomplete_chunks}
    end
  end

  defp index_chunks(paths) do
    paths
    |> Enum.map(fn path ->
      case Regex.run(~r/^chunk-(\d{5})\.mp3$/, Path.basename(path)) do
        [_, index] -> {:ok, {String.to_integer(index), path}}
        _ -> {:error, :ffmpeg_invalid_chunk_name}
      end
    end)
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, indexed}, {:ok, acc} -> {:cont, {:ok, [indexed | acc]}}
      {:error, _} = error, _acc -> {:halt, error}
    end)
    |> case do
      {:ok, indexed} -> {:ok, Enum.sort_by(indexed, &elem(&1, 0))}
      error -> error
    end
  end

  defp nonempty_file?(path) do
    match?({:ok, %{type: :regular, size: size}} when size > 0, File.stat(path))
  end

  defp probe_decoded_source_audio(ffprobe, input, timeout_ms, early_stop_max_seconds) do
    probe_timeout = min(timeout_ms, @probe_timeout_ms)
    deadline = SystemsClock.monotonic_time(:millisecond) + probe_timeout

    with {:ok, sample_rate_timeout_ms} <- remaining_probe_timeout(deadline),
         {:ok, sample_rate} <- probe_sample_rate(ffprobe, input, sample_rate_timeout_ms),
         max_samples =
           if(is_integer(early_stop_max_seconds),
             do:
               floor(
                 (early_stop_max_seconds + @duration_boundary_tolerance_seconds) * sample_rate
               ),
             else: nil
           ),
         {:ok, sample_count_timeout_ms} <- remaining_probe_timeout(deadline) do
      case probe_decoded_sample_count(ffprobe, input, sample_count_timeout_ms, max_samples) do
        {:ok, sample_count} ->
          target_sample_count =
            div(
              sample_count * @chunk_sample_rate_hz + div(sample_rate, 2),
              sample_rate
            )

          if target_sample_count > 0 do
            {:ok,
             %{
               duration_seconds: sample_count / sample_rate,
               target_sample_count: target_sample_count
             }}
          else
            {:error, :ffprobe_invalid_duration}
          end

        {:error, {:sample_count_exceeded, sample_count}} ->
          {:error,
           {:asr_audio_too_long, ceil(sample_count / sample_rate), early_stop_max_seconds}}

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp remaining_probe_timeout(deadline) do
    case deadline - SystemsClock.monotonic_time(:millisecond) do
      remaining when remaining > 0 -> {:ok, remaining}
      _remaining -> {:error, :ffprobe_timeout}
    end
  end

  defp probe_sample_rate(ffprobe, input, timeout_ms) do
    case run_executable(
           ffprobe,
           [
             "-v",
             "error",
             "-select_streams",
             "a:0",
             "-show_entries",
             "stream=sample_rate",
             "-of",
             "default=noprint_wrappers=1:nokey=1",
             input
           ],
           timeout_ms
         ) do
      {:ok, output} -> parse_positive_integer(output)
      {:error, :timeout} -> {:error, :ffprobe_timeout}
      {:error, {:exit_status, status, output}} -> {:error, {:ffprobe_failed, status, output}}
      {:error, {:start_failed, reason}} -> {:error, {:ffprobe_start_failed, reason}}
    end
  end

  defp parse_positive_integer(output) do
    case Integer.parse(String.trim(output)) do
      {value, ""} when value > 0 -> {:ok, value}
      _other -> {:error, :ffprobe_invalid_duration}
    end
  end

  defp ceil_div(dividend, divisor) when dividend > 0 and divisor > 0,
    do: div(dividend + divisor - 1, divisor)

  # MP3 container and stream durations include encoder delay/padding on the
  # ffprobe versions shipped by Ubuntu 24.04 and Debian Bookworm. Count decoded
  # frame samples instead: ffprobe applies the MP3 skip/discard metadata before
  # reporting each frame's nb_samples, so the sum is the playable ASR payload.
  # Reduce the output as it arrives because a five-minute chunk emits more than
  # the generic executable output cap.
  defp probe_decoded_sample_count(ffprobe, input, timeout_ms, max_samples \\ nil) do
    probe_timeout = min(timeout_ms, @probe_timeout_ms)

    port =
      Port.open({:spawn_executable, ffprobe}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :use_stdio,
        :hide,
        args: [
          "-v",
          "error",
          "-select_streams",
          "a:0",
          "-show_frames",
          "-show_entries",
          "frame=nb_samples",
          "-of",
          "csv=p=0",
          input
        ]
      ])

    case collect_sample_count_port(
           port,
           SystemsClock.monotonic_time(:millisecond) + probe_timeout,
           "",
           0,
           false,
           max_samples
         ) do
      {:ok, sample_count} when sample_count > 0 ->
        {:ok, sample_count}

      {:ok, _sample_count} ->
        {:error, :ffprobe_invalid_duration}

      {:error, {:sample_count_exceeded, sample_count}} ->
        {:error, {:sample_count_exceeded, sample_count}}

      {:error, :timeout} ->
        {:error, :ffprobe_timeout}

      {:error, {:exit_status, status}} ->
        {:error, {:ffprobe_failed, status, ""}}

      {:error, :invalid_sample_count} ->
        {:error, :ffprobe_invalid_duration}
    end
  rescue
    error -> {:error, {:ffprobe_start_failed, Exception.message(error)}}
  end

  defp collect_sample_count_port(port, deadline, remainder, total, invalid?, max_samples) do
    remaining = max(deadline - SystemsClock.monotonic_time(:millisecond), 0)

    SystemsClock.vreceive do
      {^port, {:data, data}} when is_binary(data) ->
        {next_remainder, next_total, next_invalid?} =
          reduce_sample_count_data(remainder <> data, total, invalid?)

        if not next_invalid? and is_integer(max_samples) and next_total > max_samples do
          close_port(port)
          {:error, {:sample_count_exceeded, next_total}}
        else
          collect_sample_count_port(
            port,
            deadline,
            next_remainder,
            next_total,
            next_invalid?,
            max_samples
          )
        end

      {^port, {:exit_status, 0}} ->
        {_remainder, final_total, final_invalid?} =
          reduce_sample_count_data(remainder <> "\n", total, invalid?)

        if final_invalid?,
          do: {:error, :invalid_sample_count},
          else: {:ok, final_total}

      {^port, {:exit_status, status}} ->
        {:error, {:exit_status, status}}
    after
      remaining ->
        close_port(port)
        {:error, :timeout}
    end
  end

  defp reduce_sample_count_data(data, total, invalid?) do
    {remainder, complete_lines} =
      data
      |> :binary.split("\n", [:global])
      |> List.pop_at(-1)

    {next_total, next_invalid?} =
      Enum.reduce(complete_lines, {total, invalid?}, fn line, {line_total, line_invalid?} ->
        case String.trim(line) do
          "" ->
            {line_total, line_invalid?}

          value ->
            case Integer.parse(value) do
              {sample_count, ""} when sample_count > 0 ->
                {line_total + sample_count, line_invalid?}

              _other ->
                {line_total, true}
            end
        end
      end)

    if byte_size(remainder) <= @sample_probe_remainder_limit do
      {remainder, next_total, next_invalid?}
    else
      {"", next_total, true}
    end
  end

  defp enforce_duration_limit(duration_seconds, max_duration_seconds)
       when duration_seconds <=
              max_duration_seconds + @duration_boundary_tolerance_seconds,
       do: :ok

  defp enforce_duration_limit(duration_seconds, max_duration_seconds),
    do: {:error, {:asr_audio_too_long, ceil(duration_seconds), max_duration_seconds}}

  defp rounded_duration_seconds(duration_seconds),
    do: duration_seconds |> round() |> max(1)

  defp phase_timeout(timeout_ms, nil), do: {:ok, timeout_ms}

  defp phase_timeout(timeout_ms, deadline_ms) when is_integer(deadline_ms) do
    remaining = deadline_ms - SystemsClock.monotonic_time(:millisecond)

    if remaining > 0,
      do: {:ok, min(timeout_ms, remaining)},
      else: {:error, :asr_batch_timeout}
  end

  defp phase_timeout(timeout_ms, _deadline_ms), do: {:ok, timeout_ms}

  defp run_ffmpeg(executable, args, timeout_ms) do
    case run_executable(executable, args, timeout_ms) do
      {:ok, output} -> {:ok, output}
      {:error, :timeout} -> {:error, :ffmpeg_timeout}
      {:error, {:exit_status, status, output}} -> {:error, {:ffmpeg_failed, status, output}}
      {:error, {:start_failed, reason}} -> {:error, {:ffmpeg_start_failed, reason}}
    end
  end

  defp run_executable(executable, args, timeout_ms, port_opts \\ []) do
    port =
      Port.open(
        {:spawn_executable, executable},
        [:binary, :exit_status, :stderr_to_stdout, :use_stdio, :hide, args: args] ++ port_opts
      )

    collect_port(port, SystemsClock.monotonic_time(:millisecond) + timeout_ms, "")
  rescue
    error -> {:error, {:start_failed, Exception.message(error)}}
  end

  defp collect_port(port, deadline, output) do
    remaining = max(deadline - SystemsClock.monotonic_time(:millisecond), 0)

    SystemsClock.vreceive do
      {^port, {:data, data}} when is_binary(data) ->
        collect_port(port, deadline, append_limited(output, data))

      {^port, {:exit_status, 0}} ->
        {:ok, output}

      {^port, {:exit_status, status}} ->
        {:error, {:exit_status, status, output}}
    after
      remaining ->
        close_port(port)
        {:error, :timeout}
    end
  end

  defp close_port(port) do
    if Port.info(port), do: Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp append_limited(output, data) do
    remaining = max(@stderr_limit - byte_size(output), 0)

    if remaining == 0 do
      output
    else
      output <> binary_part(data, 0, min(byte_size(data), remaining))
    end
  end

  defp make_temp_dir do
    dir =
      Path.join(
        System.tmp_dir!(),
        "salix-meeting-audio-#{SystemsRuntime.Proc.unique_integer([:positive, :monotonic])}"
      )

    case File.mkdir(dir) do
      :ok ->
        case File.chmod(dir, 0o700) do
          :ok ->
            {:ok, dir}

          {:error, reason} ->
            _ = File.rm_rf(dir)
            {:error, {:audio_temp_dir_chmod_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:audio_temp_dir_failed, reason}}
    end
  end

  defp safe_extension(filename) do
    extension = filename |> Path.basename() |> Path.extname() |> String.downcase()

    if extension =~ ~r/^\.[a-z0-9]{1,8}$/ do
      extension
    else
      ".audio"
    end
  end

  defp available_executable(value, _error) when is_binary(value) and value != "",
    do: {:ok, value}

  defp available_executable(_value, error), do: {:error, error}

  defp bounded_max_audio_bytes(value) when is_integer(value) and value > 0,
    do: min(value, @max_audio_bytes)

  defp bounded_max_audio_bytes(_value), do: @max_audio_bytes

  defp positive_integer_or_nil(value) when is_integer(value) and value > 0, do: value
  defp positive_integer_or_nil(_value), do: nil

  defp positive_integer(value, _default) when is_integer(value) and value > 0, do: value
  defp positive_integer(_value, default), do: default
end
