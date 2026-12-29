defmodule SalixMedia.VideoCompat do
  @moduledoc """
  Deterministic codec inspection and bounded H.264/AAC MP4 normalization for video attachments.

  Probes video/audio streams with `ffprobe` under `file`-only protocol whitelisting and
  explicit container demuxers (`mov` / `matroska`). Already universally playable
  MP4/QuickTime videos (8-bit H.264 or `hvc1` HEVC with compatible audio) return
  `{:ok, :unchanged}` without re-encoding or copying bytes.

  Videos using codecs Apple AVFoundation/Safari cannot decode in MP4 (such as VP9, VP8,
  AV1, 10-bit H.264, or WebM/MKV containers) are remuxed (`-c:v copy` when video is
  already compatible H.264) or transcoded to H.264 (`yuv420p`) + AAC MP4 (`+faststart`)
  within strict byte and time limits, streaming the output file to a caller-supplied
  consumer callback before temporary files are removed.
  """

  require SystemsRuntime.Proc

  alias SalixMedia.VideoInput

  @max_source_bytes 50 * 1024 * 1024
  @max_output_bytes 64 * 1024 * 1024
  @max_probe_output_bytes 64 * 1024
  @max_ffmpeg_log_bytes 64 * 1024
  @probe_timeout_ms 10_000
  @transcode_timeout_ms 60_000

  @mp4_mimes MapSet.new(~w(video/mp4 video/quicktime video/x-m4v))
  @h264_compatible_pix_fmts MapSet.new(~w(yuv420p yuvj420p))
  @h264_compatible_profiles MapSet.new(["constrained baseline", "baseline", "main", "high"])
  @h264_max_level 52
  @hevc_compatible_pix_fmts MapSet.new(~w(yuv420p yuvj420p yuv420p10le))
  @hevc_compatible_profiles MapSet.new(["main", "main 10"])
  @hevc_max_level 156
  @compatible_audio_codecs MapSet.new(~w(aac mp3 alac))

  @type classification ::
          :compatible
          | :no_video
          | {:remux, %{reencode_audio?: boolean(), has_audio?: boolean(), tag_hvc1?: boolean()}}
          | {:transcode, %{copy_audio?: boolean(), has_audio?: boolean()}}

  @spec max_source_bytes() :: pos_integer()
  def max_source_bytes, do: @max_source_bytes

  @spec max_output_bytes() :: pos_integer()
  def max_output_bytes, do: @max_output_bytes

  @doc """
  Classifies parsed `ffprobe` metadata for cross-platform (iOS/Safari/Web/Android) playback.
  """
  @spec classify_probe(map(), String.t()) :: classification()
  def classify_probe(%{"streams" => streams} = probe, mime)
      when is_list(streams) and is_binary(mime) do
    video = Enum.find(streams, &real_video_stream?/1)

    if is_nil(video) do
      :no_video
    else
      audio = Enum.find(streams, &(is_map(&1) and &1["codec_type"] == "audio"))
      has_audio? = not is_nil(audio)
      audio_codec = normalize_string(audio && audio["codec_name"])
      audio_ok? = not has_audio? or compatible_audio_codec?(audio_codec)

      vcodec = normalize_string(video["codec_name"])
      pix_fmt = normalize_string(video["pix_fmt"])
      vtag = normalize_string(video["codec_tag_string"])
      profile = normalize_string(video["profile"])
      level = video["level"]
      format_name = normalize_string(get_in(probe, ["format", "format_name"]))

      mp4_container? =
        MapSet.member?(@mp4_mimes, mime) and mp4_format_name?(format_name)

      h264_8bit? =
        vcodec == "h264" and
          MapSet.member?(@h264_compatible_pix_fmts, pix_fmt) and
          MapSet.member?(@h264_compatible_profiles, profile) and
          compatible_level?(level, @h264_max_level)

      hevc_remuxable? =
        vcodec == "hevc" and
          MapSet.member?(@hevc_compatible_pix_fmts, pix_fmt) and
          MapSet.member?(@hevc_compatible_profiles, profile) and
          compatible_level?(level, @hevc_max_level)

      hevc_apple? = hevc_remuxable? and vtag == "hvc1"

      cond do
        mp4_container? and (h264_8bit? or hevc_apple?) and audio_ok? ->
          :compatible

        h264_8bit? ->
          {:remux, %{reencode_audio?: not audio_ok?, has_audio?: has_audio?, tag_hvc1?: false}}

        hevc_remuxable? ->
          {:remux, %{reencode_audio?: not audio_ok?, has_audio?: has_audio?, tag_hvc1?: true}}

        true ->
          {:transcode, %{copy_audio?: has_audio? and audio_ok?, has_audio?: has_audio?}}
      end
    end
  end

  def classify_probe(_probe, _mime), do: :no_video

  @doc """
  Ensures a video attachment is universally playable (H.264/HEVC + compatible audio in MP4).

  Returns:
  - `{:ok, :unchanged}` when the input is already compatible (or contains no video stream).
  - `{:ok, {:transcoded, value}}` when remuxed/transcoded and `consume_output.(%{path, size, mime})`
    returned `{:ok, value}`.
  - `{:error, reason}` on invalid/oversized input, missing `ffmpeg`/`ffprobe`, timeout, or consumer error.
    Callers on message-delivery paths should fail open and keep the original attachment.
  """
  @spec ensure_playable(
          binary()
          | {:stream, Enumerable.t()}
          | {:stream, Enumerable.t(), non_neg_integer() | nil},
          String.t(),
          (%{path: String.t(), size: pos_integer(), mime: String.t()} ->
             {:ok, term()} | {:error, term()}),
          keyword()
        ) :: {:ok, :unchanged} | {:ok, {:transcoded, term()}} | {:error, term()}
  def ensure_playable(source, mime, consume_output, opts \\ [])
      when is_binary(mime) and is_function(consume_output, 1) and is_list(opts) do
    max_source_bytes = bounded_max(opts[:max_source_bytes], @max_source_bytes)
    max_output_bytes = bounded_max(opts[:max_output_bytes], @max_output_bytes)
    probe_timeout_ms = positive_integer(opts[:probe_timeout_ms], @probe_timeout_ms)
    transcode_timeout_ms = positive_integer(opts[:transcode_timeout_ms], @transcode_timeout_ms)
    overall_deadline_ms = if is_integer(opts[:deadline_ms]), do: opts[:deadline_ms], else: nil

    with {:ok, normalized_mime} <- validate_mime(mime),
         :ok <- precheck_source_size(source, max_source_bytes),
         {:ok, ffprobe} <- resolve_executable(opts, :ffprobe, "ffprobe"),
         {:ok, ffmpeg} <- resolve_executable(opts, :ffmpeg, "ffmpeg") do
      with_temp_dir(fn dir ->
        input = Path.join(dir, "input")
        output = Path.join(dir, "output.mp4")

        with {:ok, _size_bytes} <- write_source(source, input, max_source_bytes),
             {:ok, probe_deadline} <- stage_deadline(probe_timeout_ms, overall_deadline_ms),
             {:ok, probe, demuxer} <-
               probe_with_fallback(ffprobe, input, normalized_mime, probe_deadline) do
          case classify_probe(probe, normalized_mime) do
            :compatible ->
              {:ok, :unchanged}

            :no_video ->
              {:ok, :unchanged}

            action ->
              with {:ok, transcode_deadline} <-
                     stage_deadline(transcode_timeout_ms, overall_deadline_ms),
                   :ok <-
                     run_transcode(
                       ffmpeg,
                       input,
                       output,
                       demuxer,
                       action,
                       max_output_bytes,
                       transcode_deadline
                     ),
                   {:ok, out_size} <- validate_output_file(output, max_output_bytes),
                   {:ok, stored} <-
                     consume_output.(%{path: output, size: out_size, mime: "video/mp4"}) do
                {:ok, {:transcoded, stored}}
              end
          end
        end
      end)
    end
  end

  defp probe_with_fallback(ffprobe, input, normalized_mime, deadline) do
    demuxers = candidate_demuxers(normalized_mime)

    Enum.reduce_while(demuxers, {:error, :video_compat_unavailable}, fn demuxer, _acc ->
      case probe_video(ffprobe, input, demuxer, deadline) do
        {:ok, probe} -> {:halt, {:ok, probe, demuxer}}
        {:error, :video_compat_timeout} = timeout -> {:halt, timeout}
        {:error, _reason} -> {:cont, {:error, :video_compat_unavailable}}
      end
    end)
  end

  defp candidate_demuxers(mime) when mime in ~w(video/mp4 video/quicktime video/x-m4v),
    do: ["mov", "matroska"]

  defp candidate_demuxers(mime) when mime in ~w(video/webm video/x-matroska),
    do: ["matroska", "mov"]

  defp candidate_demuxers(_mime), do: []

  defp probe_video(ffprobe, input, demuxer, deadline) do
    args = [
      "-v",
      "error",
      "-protocol_whitelist",
      "file",
      "-max_pixels",
      "40000000",
      "-threads",
      "1",
      "-f",
      demuxer,
      "-show_entries",
      "format=format_name:stream=codec_type,codec_name,codec_tag_string,pix_fmt,profile,level:stream_disposition=attached_pic",
      "-of",
      "json",
      input
    ]

    case run_port(ffprobe, args, deadline, @max_probe_output_bytes) do
      {:ok, json} ->
        case Jason.decode(json) do
          {:ok, %{"streams" => streams} = parsed} when is_list(streams) -> {:ok, parsed}
          _ -> {:error, :video_compat_unavailable}
        end

      {:error, :timeout} ->
        {:error, :video_compat_timeout}

      _other ->
        {:error, :video_compat_unavailable}
    end
  end

  defp run_transcode(ffmpeg, input, output, demuxer, action, max_output_bytes, deadline) do
    video_args =
      case action do
        {:remux, %{tag_hvc1?: true}} ->
          ["-c:v", "copy", "-tag:v", "hvc1"]

        {:remux, _} ->
          ["-c:v", "copy"]

        {:transcode, _} ->
          [
            "-vf",
            "scale=max(2\\,trunc(iw/2)*2):max(2\\,trunc(ih/2)*2)",
            "-c:v",
            "libx264",
            "-profile:v",
            "high",
            "-preset",
            "veryfast",
            "-crf",
            "22",
            "-pix_fmt",
            "yuv420p"
          ]
      end

    audio_args =
      case action do
        {:remux, %{has_audio?: false}} -> ["-an"]
        {:remux, %{reencode_audio?: false}} -> ["-c:a", "copy"]
        {:remux, %{reencode_audio?: true}} -> ["-c:a", "aac", "-b:a", "128k"]
        {:transcode, %{has_audio?: false}} -> ["-an"]
        {:transcode, %{copy_audio?: true}} -> ["-c:a", "copy"]
        {:transcode, %{copy_audio?: false}} -> ["-c:a", "aac", "-b:a", "128k"]
      end

    args =
      [
        "-y",
        "-nostdin",
        "-hide_banner",
        "-loglevel",
        "error",
        "-protocol_whitelist",
        "file",
        "-f",
        demuxer,
        "-max_pixels",
        "40000000",
        "-threads",
        "2",
        "-i",
        input,
        "-map",
        "0:V:0",
        "-map",
        "0:a:0?",
        "-sn",
        "-dn",
        "-map_metadata",
        "-1"
      ] ++
        video_args ++
        audio_args ++
        [
          "-fs",
          Integer.to_string(max_output_bytes + 1),
          "-movflags",
          "+faststart",
          "-f",
          "mp4",
          output
        ]

    case run_port(ffmpeg, args, deadline, @max_ffmpeg_log_bytes, stderr_to_stdout: true) do
      {:ok, _log} -> :ok
      {:error, :timeout} -> {:error, :video_compat_timeout}
      _other -> {:error, :video_compat_failed}
    end
  end

  defp validate_output_file(path, max_output_bytes) do
    case File.stat(path) do
      {:ok, %{size: size}} when size > 0 and size <= max_output_bytes -> {:ok, size}
      {:ok, %{size: size}} when size > max_output_bytes -> {:error, :output_oversized}
      _ -> {:error, :video_compat_failed}
    end
  end

  defp real_video_stream?(%{"codec_type" => "video"} = stream) do
    get_in(stream, ["disposition", "attached_pic"]) not in [1, true, "1"]
  end

  defp real_video_stream?(_), do: false

  defp compatible_level?(level, max_level) when is_integer(level) and level > 0,
    do: level <= max_level

  defp compatible_level?(_level, _max_level), do: true

  defp compatible_audio_codec?(codec) when is_binary(codec) do
    MapSet.member?(@compatible_audio_codecs, codec)
  end

  defp compatible_audio_codec?(_), do: false

  defp mp4_format_name?(format_name) when is_binary(format_name) do
    parts = String.split(format_name, ",")
    Enum.any?(parts, &(&1 in ["mp4", "mov", "m4a", "m4v"]))
  end

  defp mp4_format_name?(_), do: false

  defp normalize_string(value) when is_binary(value),
    do: value |> String.trim() |> String.downcase()

  defp normalize_string(_), do: ""

  defp validate_mime(mime) do
    case VideoInput.mime_for(mime, "") do
      {:ok, normalized} -> {:ok, normalized}
      {:error, _} -> {:error, :unsupported_format}
    end
  end

  defp precheck_source_size(body, _max) when is_binary(body) and byte_size(body) == 0,
    do: {:error, :empty}

  defp precheck_source_size(body, max) when is_binary(body) and byte_size(body) > max,
    do: {:error, :oversized}

  defp precheck_source_size(body, _max) when is_binary(body), do: :ok

  defp precheck_source_size({:stream, _stream, size}, _max) when is_integer(size) and size <= 0,
    do: {:error, :empty}

  defp precheck_source_size({:stream, _stream, size}, max) when is_integer(size) and size > max,
    do: {:error, :oversized}

  defp precheck_source_size({:stream, _stream, _size}, _max), do: :ok
  defp precheck_source_size({:stream, _stream}, _max), do: :ok
  defp precheck_source_size(_other, _max), do: {:error, :video_compat_unavailable}

  defp resolve_executable(opts, key, default_name) do
    exec =
      case Keyword.fetch(opts, key) do
        {:ok, value} -> value
        :error -> System.find_executable(default_name)
      end

    if is_binary(exec) and exec != "", do: {:ok, exec}, else: {:error, :video_compat_unavailable}
  end

  defp with_temp_dir(fun) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "salix-vcompat-#{Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)}"
      )

    try do
      File.mkdir!(dir)
      File.chmod!(dir, 0o700)
      fun.(dir)
    rescue
      _ -> {:error, :video_compat_unavailable}
    after
      File.rm_rf(dir)
    end
  end

  defp write_source(body, path, max_bytes) when is_binary(body) do
    size = byte_size(body)

    cond do
      size == 0 ->
        {:error, :empty}

      size > max_bytes ->
        {:error, :oversized}

      true ->
        case File.write(path, body, [:binary]) do
          :ok -> {:ok, size}
          {:error, _} -> {:error, :video_compat_unavailable}
        end
    end
  end

  defp write_source({:stream, stream, _expected_size}, path, max_bytes),
    do: write_source({:stream, stream}, path, max_bytes)

  defp write_source({:stream, stream}, path, max_bytes) do
    case File.open(path, [:write, :binary]) do
      {:ok, device} ->
        try do
          result =
            Enum.reduce_while(stream, {:ok, 0}, fn chunk, {:ok, total} ->
              bin = IO.iodata_to_binary(chunk)
              next_total = total + byte_size(bin)

              cond do
                next_total > max_bytes ->
                  {:halt, {:error, :oversized}}

                bin == "" ->
                  {:cont, {:ok, total}}

                true ->
                  case :file.write(device, bin) do
                    :ok -> {:cont, {:ok, next_total}}
                    {:error, _} -> {:halt, {:error, :video_compat_unavailable}}
                  end
              end
            end)

          case result do
            {:ok, 0} -> {:error, :empty}
            {:ok, total} -> {:ok, total}
            {:error, _} = err -> err
          end
        after
          File.close(device)
        end

      {:error, _} ->
        {:error, :video_compat_unavailable}
    end
  end

  defp stage_deadline(stage_timeout_ms, overall_deadline_ms) do
    now = SystemsClock.monotonic_time(:millisecond)
    stage_deadline = now + stage_timeout_ms

    deadline =
      if is_integer(overall_deadline_ms),
        do: min(stage_deadline, overall_deadline_ms),
        else: stage_deadline

    if deadline <= now, do: {:error, :video_compat_timeout}, else: {:ok, deadline}
  end

  defp run_port(executable, args, deadline, max_output_bytes, port_opts \\ []) do
    opts =
      [:binary, :exit_status, :use_stdio, :hide, args: args] ++
        if(Keyword.get(port_opts, :stderr_to_stdout, false), do: [:stderr_to_stdout], else: [])

    port = Port.open({:spawn_executable, executable}, opts)

    try do
      case collect_port(port, deadline, max_output_bytes, "") do
        {:error, :timeout} = timeout ->
          kill_port_os_pid(port)
          timeout

        {:error, :oversized} = oversized ->
          kill_port_os_pid(port)
          oversized

        other ->
          other
      end
    after
      close_port(port)
    end
  rescue
    _ -> {:error, :video_compat_unavailable}
  end

  defp kill_port_os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} when is_integer(os_pid) ->
        pid = Integer.to_string(os_pid)

        case System.find_executable("kill") do
          kill when is_binary(kill) ->
            _ = System.cmd(kill, ["-KILL", pid], stderr_to_stdout: true)

          nil ->
            :ok
        end

        :ok

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  defp collect_port(port, deadline, max_output_bytes, output) do
    remaining = max(deadline - SystemsClock.monotonic_time(:millisecond), 0)

    SystemsRuntime.Proc.receive do
      {^port, {:data, data}} when is_binary(data) ->
        if byte_size(output) + byte_size(data) <= max_output_bytes do
          collect_port(port, deadline, max_output_bytes, output <> data)
        else
          {:error, :oversized}
        end

      {^port, {:exit_status, 0}} ->
        {:ok, output}

      {^port, {:exit_status, _status}} ->
        {:error, :video_compat_failed}
    after
      remaining ->
        {:error, :timeout}
    end
  end

  defp close_port(port) do
    if Port.info(port), do: Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp bounded_max(value, default) when is_integer(value) and value > 0, do: min(value, default)
  defp bounded_max(_value, default), do: default

  defp positive_integer(value, _default) when is_integer(value) and value > 0, do: value
  defp positive_integer(_value, default), do: default
end
