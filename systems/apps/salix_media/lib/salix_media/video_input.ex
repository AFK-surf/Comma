defmodule SalixMedia.VideoInput do
  @moduledoc """
  Bounded keyframe extraction for short video attachments; original bytes are never modified.

  Probes video metadata with `ffprobe` and extracts evenly spaced JPEG keyframes
  with `ffmpeg` (at most 1280px per side, 512 KiB per frame, no metadata, forced
  container demuxer and `file`-only protocol whitelist). Accepts an in-memory
  binary or a chunk stream up to 25 MiB.
  """

  require SystemsRuntime.Proc

  @max_source_bytes 25 * 1024 * 1024
  @max_frame_bytes 512 * 1024
  @max_probe_output_bytes 64 * 1024
  @default_max_frames 4
  @max_frames_cap 8
  @default_max_dimension 1280
  @min_dimension 64
  @max_dimension_cap 1536
  @probe_timeout_ms 10_000
  @extract_timeout_ms 15_000

  @supported_mimes MapSet.new(~w(
    video/mp4
    video/quicktime
    video/x-m4v
    video/webm
    video/x-matroska
  ))

  @extensions %{
    ".mp4" => "video/mp4",
    ".mov" => "video/quicktime",
    ".m4v" => "video/x-m4v",
    ".webm" => "video/webm",
    ".mkv" => "video/x-matroska"
  }

  @type frame :: %{timestamp_ms: non_neg_integer(), mime: String.t(), data: binary()}
  @type extraction :: %{
          frames: [frame()],
          duration_ms: non_neg_integer() | nil,
          has_audio?: boolean(),
          mime: String.t(),
          size_bytes: pos_integer(),
          sha256: String.t()
        }

  @spec max_source_bytes() :: pos_integer()
  def max_source_bytes, do: @max_source_bytes

  @spec supported_mime?(term()) :: boolean()
  def supported_mime?(mime) when is_binary(mime) do
    MapSet.member?(@supported_mimes, normalize_mime(mime))
  end

  def supported_mime?(_mime), do: false

  @spec video_path?(term()) :: boolean()
  def video_path?(path) when is_binary(path) do
    match?({:ok, _mime}, mime_for_path(path))
  end

  def video_path?(_path), do: false

  @spec mime_for_path(term()) :: {:ok, String.t()} | :error
  def mime_for_path(path) when is_binary(path) do
    ext = path |> String.trim() |> Path.extname() |> String.downcase()
    Map.fetch(@extensions, ext)
  end

  def mime_for_path(_path), do: :error

  @spec mime_for(term(), term()) :: {:ok, String.t()} | {:error, :unsupported_format}
  def mime_for(content_type, filename) do
    normalized = normalize_mime(content_type)

    cond do
      is_binary(normalized) and MapSet.member?(@supported_mimes, normalized) ->
        {:ok, normalized}

      normalized in [nil, "", "application/octet-stream"] ->
        case mime_for_path(filename) do
          {:ok, mime} -> {:ok, mime}
          :error -> {:error, :unsupported_format}
        end

      true ->
        {:error, :unsupported_format}
    end
  end

  @doc """
  Extracts bounded JPEG keyframes and container metadata (`duration_ms`, `has_audio?`)
  from a video binary or chunk stream.
  """
  @spec extract_frames(
          binary()
          | {:stream, Enumerable.t()}
          | {:stream, Enumerable.t(), non_neg_integer() | nil},
          String.t(),
          keyword()
        ) :: {:ok, extraction()} | {:error, atom()}
  def extract_frames(source, mime, opts \\ []) when is_binary(mime) and is_list(opts) do
    max_source_bytes = bounded_max_source_bytes(opts[:max_source_bytes])
    max_frames = bounded_max_frames(opts[:max_frames])
    max_dim = bounded_max_dimension(opts[:max_dimension])
    probe_timeout_ms = positive_integer(opts[:probe_timeout_ms], @probe_timeout_ms)
    extract_timeout_ms = positive_integer(opts[:extract_timeout_ms], @extract_timeout_ms)
    overall_deadline_ms = if is_integer(opts[:deadline_ms]), do: opts[:deadline_ms], else: nil

    with {:ok, normalized_mime} <- validate_mime(mime),
         {:ok, demuxer} <- demuxer_for(normalized_mime),
         :ok <- precheck_source_size(source, max_source_bytes),
         {:ok, ffmpeg} <- resolve_executable(opts, :ffmpeg, "ffmpeg"),
         {:ok, ffprobe} <- resolve_executable(opts, :ffprobe, "ffprobe") do
      with_temp_dir(fn dir ->
        input = Path.join(dir, "input")

        with {:ok, size_bytes, sha256} <- write_source(source, input, max_source_bytes),
             {:ok, probe_deadline} <- stage_deadline(probe_timeout_ms, overall_deadline_ms),
             {:ok, %{duration_ms: duration_ms, has_audio?: has_audio?}} <-
               probe_video(ffprobe, input, demuxer, probe_deadline),
             {:ok, extract_deadline} <- stage_deadline(extract_timeout_ms, overall_deadline_ms),
             {:ok, frames} <-
               sample_frames(
                 ffmpeg,
                 input,
                 demuxer,
                 sample_timestamps(duration_ms, max_frames),
                 max_dim,
                 extract_deadline
               ) do
          {:ok,
           %{
             frames: frames,
             duration_ms: duration_ms,
             has_audio?: has_audio?,
             mime: normalized_mime,
             size_bytes: size_bytes,
             sha256: sha256
           }}
        end
      end)
    end
  end

  defp stage_deadline(stage_timeout_ms, overall_deadline_ms) do
    now = SystemsClock.monotonic_time(:millisecond)
    stage_deadline = now + stage_timeout_ms

    deadline =
      if is_integer(overall_deadline_ms),
        do: min(stage_deadline, overall_deadline_ms),
        else: stage_deadline

    if deadline <= now, do: {:error, :video_preview_timeout}, else: {:ok, deadline}
  end

  defp validate_mime(mime) do
    normalized = normalize_mime(mime)

    if is_binary(normalized) and MapSet.member?(@supported_mimes, normalized) do
      {:ok, normalized}
    else
      {:error, :unsupported_format}
    end
  end

  defp normalize_mime(value) when is_binary(value) do
    case value |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase() do
      "video/m4v" -> "video/x-m4v"
      "" -> nil
      other -> other
    end
  end

  defp normalize_mime(_value), do: nil

  defp demuxer_for(mime) when mime in ~w(video/mp4 video/quicktime video/x-m4v), do: {:ok, "mov"}
  defp demuxer_for(mime) when mime in ~w(video/webm video/x-matroska), do: {:ok, "matroska"}
  defp demuxer_for(_mime), do: {:error, :unsupported_format}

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
  defp precheck_source_size(_other, _max), do: {:error, :video_preview_unavailable}

  defp resolve_executable(opts, key, default_name) do
    exec =
      case Keyword.fetch(opts, key) do
        {:ok, value} -> value
        :error -> System.find_executable(default_name)
      end

    if is_binary(exec) and exec != "", do: {:ok, exec}, else: {:error, :video_preview_unavailable}
  end

  defp with_temp_dir(fun) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "salix-video-#{Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)}"
      )

    try do
      File.mkdir!(dir)
      File.chmod!(dir, 0o700)
      fun.(dir)
    rescue
      _ -> {:error, :video_preview_unavailable}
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
          :ok ->
            sha256 = :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)
            {:ok, size, sha256}

          {:error, _} ->
            {:error, :video_preview_unavailable}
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
            Enum.reduce_while(stream, {:ok, 0, :crypto.hash_init(:sha256)}, fn chunk,
                                                                               {:ok, total,
                                                                                hash_ctx} ->
              bin = IO.iodata_to_binary(chunk)
              next_total = total + byte_size(bin)

              cond do
                next_total > max_bytes ->
                  {:halt, {:error, :oversized}}

                bin == "" ->
                  {:cont, {:ok, total, hash_ctx}}

                true ->
                  case :file.write(device, bin) do
                    :ok ->
                      {:cont, {:ok, next_total, :crypto.hash_update(hash_ctx, bin)}}

                    {:error, _} ->
                      {:halt, {:error, :video_preview_unavailable}}
                  end
              end
            end)

          case result do
            {:ok, 0, _hash_ctx} ->
              {:error, :empty}

            {:ok, total, hash_ctx} ->
              sha256 = hash_ctx |> :crypto.hash_final() |> Base.encode16(case: :lower)
              {:ok, total, sha256}

            {:error, _} = err ->
              err
          end
        after
          File.close(device)
        end

      {:error, _} ->
        {:error, :video_preview_unavailable}
    end
  end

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
      "format=duration:stream=codec_type,duration",
      "-of",
      "json",
      input
    ]

    case run_port(ffprobe, args, deadline, @max_probe_output_bytes) do
      {:ok, json} ->
        parse_probe_json(json)

      {:error, :timeout} ->
        {:error, :video_preview_timeout}

      _other ->
        {:error, :video_preview_unavailable}
    end
  end

  defp parse_probe_json(json) do
    with {:ok, %{"streams" => streams} = parsed} when is_list(streams) <- Jason.decode(json) do
      video_stream = Enum.find(streams, &(is_map(&1) and &1["codec_type"] == "video"))

      if is_nil(video_stream) do
        {:error, :no_video_stream}
      else
        has_audio? = Enum.any?(streams, &(is_map(&1) and &1["codec_type"] == "audio"))

        duration_ms =
          parse_duration_ms(get_in(parsed, ["format", "duration"])) ||
            parse_duration_ms(video_stream["duration"])

        {:ok, %{duration_ms: duration_ms, has_audio?: has_audio?}}
      end
    else
      _ -> {:error, :video_preview_unavailable}
    end
  end

  defp parse_duration_ms(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {seconds, ""} when seconds > 0.0 and seconds < 86_400.0 -> round(seconds * 1000)
      _ -> nil
    end
  end

  defp parse_duration_ms(value) when is_number(value) and value > 0 and value < 86_400 do
    round(value * 1000)
  end

  defp parse_duration_ms(_value), do: nil

  @doc false
  def sample_timestamps(duration_ms, max_frames)
      when is_integer(duration_ms) and duration_ms >= 1_500 and is_integer(max_frames) and
             max_frames > 1 do
    count = min(max_frames, max(1, div(duration_ms, 800)))

    if count <= 1 do
      [0]
    else
      Enum.map(0..(count - 1), fn idx ->
        trunc(duration_ms * (2 * idx + 1) / (2 * count))
      end)
    end
  end

  def sample_timestamps(_duration_ms, _max_frames), do: [0]

  defp sample_frames(ffmpeg, input, demuxer, timestamps, max_dim, deadline) do
    {frames_rev, timed_out?} =
      Enum.reduce_while(timestamps, {[], false}, fn ts_ms, {acc, _timed_out} ->
        if SystemsClock.monotonic_time(:millisecond) >= deadline do
          {:halt, {acc, true}}
        else
          case extract_single_frame(ffmpeg, input, demuxer, ts_ms, max_dim, deadline) do
            {:ok, jpeg} ->
              frame = %{timestamp_ms: ts_ms, mime: "image/jpeg", data: jpeg}
              {:cont, {[frame | acc], false}}

            {:error, :timeout} ->
              {:halt, {acc, true}}

            {:error, _reason} ->
              {:cont, {acc, false}}
          end
        end
      end)

    cond do
      frames_rev != [] ->
        {:ok, Enum.reverse(frames_rev)}

      timed_out? ->
        {:error, :video_preview_timeout}

      0 not in timestamps and SystemsClock.monotonic_time(:millisecond) < deadline ->
        case extract_single_frame(ffmpeg, input, demuxer, 0, max_dim, deadline) do
          {:ok, jpeg} -> {:ok, [%{timestamp_ms: 0, mime: "image/jpeg", data: jpeg}]}
          {:error, :timeout} -> {:error, :video_preview_timeout}
          {:error, _reason} -> {:error, :video_preview_unavailable}
        end

      true ->
        {:error, :video_preview_unavailable}
    end
  end

  defp extract_single_frame(ffmpeg, input, demuxer, ts_ms, max_dim, deadline) do
    case run_frame_ffmpeg(ffmpeg, input, demuxer, ts_ms, max_dim, "8", deadline) do
      {:error, :oversized} ->
        run_frame_ffmpeg(ffmpeg, input, demuxer, ts_ms, max_dim, "14", deadline)

      other ->
        other
    end
  end

  defp run_frame_ffmpeg(ffmpeg, input, demuxer, ts_ms, max_dim, quality, deadline) do
    seek_args = if ts_ms > 0, do: ["-ss", format_seconds(ts_ms)], else: []

    args =
      [
        "-nostdin",
        "-hide_banner",
        "-loglevel",
        "quiet",
        "-protocol_whitelist",
        "file",
        "-f",
        demuxer
      ] ++
        seek_args ++
        [
          "-max_pixels",
          "40000000",
          "-threads",
          "1",
          "-i",
          input,
          "-frames:v",
          "1",
          "-an",
          "-sn",
          "-dn",
          "-map_metadata",
          "-1",
          "-vf",
          "scale=w='min(#{max_dim},iw)':h='min(#{max_dim},ih)':force_original_aspect_ratio=decrease",
          "-threads",
          "1",
          "-c:v",
          "mjpeg",
          "-q:v",
          quality,
          "-f",
          "image2pipe",
          "pipe:1"
        ]

    case run_port(ffmpeg, args, deadline, @max_frame_bytes) do
      {:ok, <<0xFF, 0xD8, _::binary>> = jpeg} -> {:ok, jpeg}
      {:ok, _other} -> {:error, :video_preview_unavailable}
      {:error, _} = err -> err
    end
  end

  defp run_port(executable, args, deadline, max_output_bytes) do
    port =
      Port.open(
        {:spawn_executable, executable},
        [:binary, :exit_status, :use_stdio, :hide, args: args]
      )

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
    _ -> {:error, :video_preview_unavailable}
  end

  defp kill_port_os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} when is_integer(os_pid) ->
        pid = Integer.to_string(os_pid)

        case System.find_executable("sh") do
          sh when is_binary(sh) ->
            _ = System.cmd(sh, ["-c", "kill -9 \"$1\" 2>/dev/null || true", "_", pid])

          nil ->
            _ = System.cmd("kill", ["-KILL", pid], stderr_to_stdout: true)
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
        {:error, :video_preview_unavailable}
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

  defp format_seconds(ms) when is_integer(ms) and ms >= 0 do
    whole = div(ms, 1000)
    frac = ms |> rem(1000) |> Integer.to_string() |> String.pad_leading(3, "0")
    "#{whole}.#{frac}"
  end

  defp bounded_max_source_bytes(value) when is_integer(value) and value > 0,
    do: min(value, @max_source_bytes)

  defp bounded_max_source_bytes(_value), do: @max_source_bytes

  defp bounded_max_frames(value) when is_integer(value) and value > 0,
    do: min(value, @max_frames_cap)

  defp bounded_max_frames(_value), do: @default_max_frames

  defp bounded_max_dimension(value) when is_integer(value) and value >= @min_dimension,
    do: min(value, @max_dimension_cap)

  defp bounded_max_dimension(_value), do: @default_max_dimension

  defp positive_integer(value, _default) when is_integer(value) and value > 0, do: value
  defp positive_integer(_value, default), do: default
end
