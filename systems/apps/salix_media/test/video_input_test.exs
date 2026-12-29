defmodule SalixMedia.VideoInputTest do
  use SystemsClock.Case, async: true

  alias SalixMedia.VideoInput

  @missing_media_tools is_nil(System.find_executable("ffmpeg")) or
                         is_nil(System.find_executable("ffprobe"))

  test "recognizes supported video mimes and extensions" do
    assert VideoInput.supported_mime?("video/quicktime")
    assert VideoInput.supported_mime?("video/mp4; codecs=avc1")
    assert VideoInput.supported_mime?("video/webm")
    assert VideoInput.supported_mime?("video/x-matroska")
    refute VideoInput.supported_mime?("image/png")
    refute VideoInput.supported_mime?("application/pdf")

    assert VideoInput.video_path?("/imessage/attachments/IMG_1736.MOV")
    assert VideoInput.video_path?("/clip.mp4")
    refute VideoInput.video_path?("/pic.png")

    assert {:ok, "video/quicktime"} =
             VideoInput.mime_for("application/octet-stream", "IMG_1736.mov")

    assert {:error, :unsupported_format} =
             VideoInput.mime_for("application/pdf", "report.pdf")
  end

  test "rejects empty, oversized, and unsupported inputs before running ffmpeg" do
    assert {:error, :empty} = VideoInput.extract_frames("", "video/mp4")

    assert {:error, :unsupported_format} =
             VideoInput.extract_frames("bytes", "application/pdf")

    assert {:error, :oversized} =
             VideoInput.extract_frames(<<0, 1, 2, 3, 4>>, "video/mp4", max_source_bytes: 4)

    assert {:error, :oversized} =
             VideoInput.extract_frames({:stream, ["ab", "cd"], 5}, "video/mp4",
               max_source_bytes: 4
             )

    # Stream without known size halts as soon as streamed bytes cross max_source_bytes.
    chunks =
      Stream.map(1..10, fn
        n when n <= 3 -> <<1, 2>>
        _ -> flunk("stream was not halted after exceeding max_source_bytes")
      end)

    assert {:error, :oversized} =
             VideoInput.extract_frames({:stream, chunks}, "video/mp4",
               max_source_bytes: 4,
               ffmpeg: "/bin/true",
               ffprobe: "/bin/true"
             )
  end

  @tag skip: @missing_media_tools && "ffmpeg and ffprobe are required"
  test "extracts evenly spaced JPEG keyframes and metadata from mov, mp4, and webm videos" do
    dir = unique_temp_dir()
    on_exit(fn -> File.rm_rf(dir) end)

    mov_bytes = make_video!(dir, "sample.mov", "mov", "mpeg4", "aac", duration: 4, audio: true)

    assert {:ok,
            %{
              frames: frames,
              duration_ms: duration_ms,
              has_audio?: true,
              mime: "video/quicktime",
              size_bytes: size_bytes,
              sha256: sha256
            }} = VideoInput.extract_frames(mov_bytes, "video/quicktime", max_frames: 4)

    assert size_bytes == byte_size(mov_bytes)
    assert sha256 == :crypto.hash(:sha256, mov_bytes) |> Base.encode16(case: :lower)
    assert duration_ms in 3_500..4_500
    assert length(frames) == 4

    for frame <- frames do
      assert frame.mime == "image/jpeg"
      assert <<0xFF, 0xD8, _::binary>> = frame.data
      assert byte_size(frame.data) <= 512 * 1024
    end

    assert Enum.map(frames, & &1.timestamp_ms) == Enum.sort(Enum.map(frames, & &1.timestamp_ms))

    # Stream input produces the same bounded extraction without requiring full-body read.
    chunks = for <<chunk::binary-size(1024) <- mov_bytes>>, do: chunk
    tail_offset = length(chunks) * 1024
    tail = binary_part(mov_bytes, tail_offset, byte_size(mov_bytes) - tail_offset)
    stream = chunks ++ if(tail == "", do: [], else: [tail])

    assert {:ok, %{frames: stream_frames, has_audio?: true, size_bytes: ^size_bytes}} =
             VideoInput.extract_frames({:stream, stream, size_bytes}, "video/quicktime",
               max_frames: 2
             )

    assert length(stream_frames) == 2

    # Silent webm video reports has_audio?: false.
    webm_bytes = make_video!(dir, "silent.webm", "webm", "libvpx", nil, duration: 2, audio: false)

    assert {:ok, %{frames: webm_frames, has_audio?: false, mime: "video/webm"}} =
             VideoInput.extract_frames(webm_bytes, "video/webm")

    assert length(webm_frames) >= 1
    assert <<0xFF, 0xD8, _::binary>> = hd(webm_frames).data
  end

  @tag skip: @missing_media_tools && "ffmpeg and ffprobe are required"
  test "rejects audio-only containers and corrupt bytes cleanly" do
    dir = unique_temp_dir()
    on_exit(fn -> File.rm_rf(dir) end)

    audio_only_path = Path.join(dir, "audio-only.mp4")

    {_, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-y",
          "-loglevel",
          "error",
          "-f",
          "lavfi",
          "-i",
          "sine=frequency=440:duration=2",
          "-c:a",
          "aac",
          "-f",
          "mp4",
          audio_only_path
        ],
        stderr_to_stdout: true
      )

    assert {:error, :no_video_stream} =
             VideoInput.extract_frames(File.read!(audio_only_path), "video/mp4")

    assert {:error, :video_preview_unavailable} =
             VideoInput.extract_frames("not a real video file", "video/mp4")
  end

  test "returns timeout when ffprobe stalls past deadline" do
    dir = unique_temp_dir()
    on_exit(fn -> File.rm_rf(dir) end)

    slow_probe = Path.join(dir, "slow-ffprobe")
    File.write!(slow_probe, "#!/bin/sh\nsleep 2\n")
    File.chmod!(slow_probe, 0o700)

    assert {:error, :video_preview_timeout} =
             VideoInput.extract_frames("fake-video", "video/mp4",
               ffprobe: slow_probe,
               ffmpeg: slow_probe,
               probe_timeout_ms: 50
             )
  end

  defp unique_temp_dir do
    dir =
      Path.join(
        System.tmp_dir!(),
        "salix-video-test-#{Base.url_encode64(SystemsRuntime.Proc.random_bytes(12), padding: false)}"
      )

    File.mkdir_p!(dir)
    dir
  end

  defp make_video!(dir, filename, format, vcodec, acodec, opts) do
    path = Path.join(dir, filename)
    duration = Keyword.fetch!(opts, :duration)

    args =
      [
        "-y",
        "-loglevel",
        "error",
        "-f",
        "lavfi",
        "-i",
        "testsrc=duration=#{duration}:size=320x240:rate=5"
      ] ++
        if(Keyword.get(opts, :audio, false),
          do: ["-f", "lavfi", "-i", "sine=frequency=440:duration=#{duration}"],
          else: []
        ) ++
        ["-c:v", vcodec] ++
        if(acodec, do: ["-c:a", acodec], else: ["-an"]) ++
        ["-f", format, path]

    {output, 0} = System.cmd("ffmpeg", args, stderr_to_stdout: true)
    _ = output
    File.read!(path)
  end
end
