defmodule SalixMedia.VideoCompatTest do
  use SystemsClock.Case, async: false

  alias SalixMedia.VideoCompat

  @missing_media_tools is_nil(System.find_executable("ffmpeg")) or
                         is_nil(System.find_executable("ffprobe"))

  test "classify_probe recognizes compatible H.264/HEVC MP4, remuxable H.264/HEVC, attached_pic, and incompatible codecs" do
    # Compatible H.264 8-bit High + AAC in MP4 -> unchanged.
    assert :compatible ==
             VideoCompat.classify_probe(
               %{
                 "format" => %{"format_name" => "mov,mp4,m4a,3gp,3g2,mj2"},
                 "streams" => [
                   %{
                     "codec_type" => "video",
                     "codec_name" => "h264",
                     "pix_fmt" => "yuv420p",
                     "profile" => "High",
                     "level" => 41
                   },
                   %{"codec_type" => "audio", "codec_name" => "aac"}
                 ]
               },
               "video/mp4"
             )

    # Compatible HEVC (hvc1) Main 10 + AAC in QuickTime MOV -> unchanged.
    assert :compatible ==
             VideoCompat.classify_probe(
               %{
                 "format" => %{"format_name" => "mov,mp4,m4a,3gp,3g2,mj2"},
                 "streams" => [
                   %{
                     "codec_type" => "video",
                     "codec_name" => "hevc",
                     "codec_tag_string" => "hvc1",
                     "pix_fmt" => "yuv420p10le",
                     "profile" => "Main 10",
                     "level" => 150
                   },
                   %{"codec_type" => "audio", "codec_name" => "aac"}
                 ]
               },
               "video/quicktime"
             )

    # Non-hvc1 HEVC (hev1) in MP4 -> fast stream-copy remux with -tag:v hvc1.
    assert {:remux, %{reencode_audio?: false, has_audio?: true, tag_hvc1?: true}} ==
             VideoCompat.classify_probe(
               %{
                 "format" => %{"format_name" => "mov,mp4,m4a,3gp,3g2,mj2"},
                 "streams" => [
                   %{
                     "codec_type" => "video",
                     "codec_name" => "hevc",
                     "codec_tag_string" => "hev1",
                     "pix_fmt" => "yuv420p",
                     "profile" => "Main",
                     "level" => 120
                   },
                   %{"codec_type" => "audio", "codec_name" => "aac"}
                 ]
               },
               "video/mp4"
             )

    # Lossless H.264 (High 4:4:4 Predictive even with yuv420p) -> transcode to High 8-bit.
    assert {:transcode, %{copy_audio?: true, has_audio?: true}} ==
             VideoCompat.classify_probe(
               %{
                 "format" => %{"format_name" => "mov,mp4,m4a,3gp,3g2,mj2"},
                 "streams" => [
                   %{
                     "codec_type" => "video",
                     "codec_name" => "h264",
                     "pix_fmt" => "yuv420p",
                     "profile" => "High 4:4:4 Predictive",
                     "level" => 40
                   },
                   %{"codec_type" => "audio", "codec_name" => "aac"}
                 ]
               },
               "video/mp4"
             )

    # VP9-in-MP4 with AAC audio (Instagram Reel failure case) -> transcode video, copy AAC audio.
    assert {:transcode, %{copy_audio?: true, has_audio?: true}} ==
             VideoCompat.classify_probe(
               %{
                 "format" => %{"format_name" => "mov,mp4,m4a,3gp,3g2,mj2"},
                 "streams" => [
                   %{"codec_type" => "video", "codec_name" => "vp9", "pix_fmt" => "yuv420p"},
                   %{"codec_type" => "audio", "codec_name" => "aac"}
                 ]
               },
               "video/mp4"
             )

    # H.264 8-bit + Opus in MKV -> fast remux video copy, reencode audio to AAC.
    assert {:remux, %{reencode_audio?: true, has_audio?: true, tag_hvc1?: false}} ==
             VideoCompat.classify_probe(
               %{
                 "format" => %{"format_name" => "matroska,webm"},
                 "streams" => [
                   %{
                     "codec_type" => "video",
                     "codec_name" => "h264",
                     "pix_fmt" => "yuv420p",
                     "profile" => "Main",
                     "level" => 31
                   },
                   %{"codec_type" => "audio", "codec_name" => "opus"}
                 ]
               },
               "video/x-matroska"
             )

    # H.264 + raw PCM audio -> must reencode PCM to AAC (never copy ipcm into MP4).
    assert {:remux, %{reencode_audio?: true, has_audio?: true, tag_hvc1?: false}} ==
             VideoCompat.classify_probe(
               %{
                 "format" => %{"format_name" => "mov,mp4,m4a,3gp,3g2,mj2"},
                 "streams" => [
                   %{
                     "codec_type" => "video",
                     "codec_name" => "h264",
                     "pix_fmt" => "yuv420p",
                     "profile" => "High",
                     "level" => 40
                   },
                   %{"codec_type" => "audio", "codec_name" => "pcm_s16le"}
                 ]
               },
               "video/quicktime"
             )

    # 10-bit H.264 in MP4 -> transcode to 8-bit yuv420p.
    assert {:transcode, %{copy_audio?: false, has_audio?: false}} ==
             VideoCompat.classify_probe(
               %{
                 "format" => %{"format_name" => "mov,mp4,m4a,3gp,3g2,mj2"},
                 "streams" => [
                   %{
                     "codec_type" => "video",
                     "codec_name" => "h264",
                     "pix_fmt" => "yuv420p10le",
                     "profile" => "High 10",
                     "level" => 40
                   }
                 ]
               },
               "video/mp4"
             )

    # Audio-only container with embedded MJPEG cover art (attached_pic) -> :no_video.
    assert :no_video ==
             VideoCompat.classify_probe(
               %{
                 "format" => %{"format_name" => "mov,mp4,m4a,3gp,3g2,mj2"},
                 "streams" => [
                   %{"codec_type" => "audio", "codec_name" => "aac"},
                   %{
                     "codec_type" => "video",
                     "codec_name" => "mjpeg",
                     "pix_fmt" => "yuvj420p",
                     "disposition" => %{"attached_pic" => 1}
                   }
                 ]
               },
               "video/mp4"
             )
  end

  test "rejects empty, oversized, and unsupported inputs before running ffmpeg" do
    noop = fn _ -> flunk("consumer should not be called") end

    assert {:error, :empty} = VideoCompat.ensure_playable("", "video/mp4", noop)

    assert {:error, :unsupported_format} =
             VideoCompat.ensure_playable("bytes", "application/pdf", noop)

    assert {:error, :oversized} =
             VideoCompat.ensure_playable(<<1, 2, 3, 4, 5>>, "video/mp4", noop,
               max_source_bytes: 4
             )

    assert {:error, :oversized} =
             VideoCompat.ensure_playable({:stream, ["ab", "cd"], 5}, "video/mp4", noop,
               max_source_bytes: 4
             )
  end

  @tag skip: @missing_media_tools && "ffmpeg and ffprobe are required"
  test "leaves compatible H.264/AAC MP4 unchanged and transcodes VP9/WebM to H.264/AAC MP4" do
    dir = unique_temp_dir()
    on_exit(fn -> File.rm_rf(dir) end)

    # 1. Already compatible H.264 + AAC MP4 -> zero transcode.
    h264_mp4 =
      make_video!(dir, "ok.mp4", "mp4", "libx264", "aac", pix_fmt: "yuv420p", size: "320x240")

    assert {:ok, :unchanged} =
             VideoCompat.ensure_playable(h264_mp4, "video/mp4", fn _ ->
               flunk("compatible H.264 MP4 must not be transcoded")
             end)

    # 2. Incompatible WebM/VP8 (with odd dimensions 321x241 to verify even scaling for libx264) -> H.264 + AAC MP4.
    vp8_webm = make_video!(dir, "clip.webm", "webm", "libvpx", "libopus", size: "321x241")

    assert {:ok, {:transcoded, transcoded_bytes}} =
             VideoCompat.ensure_playable(vp8_webm, "video/webm", fn %{
                                                                      path: out_path,
                                                                      mime: "video/mp4",
                                                                      size: size
                                                                    } ->
               bytes = File.read!(out_path)
               assert byte_size(bytes) == size
               assert size > 0
               {:ok, bytes}
             end)

    out_file = Path.join(dir, "verified.mp4")
    File.write!(out_file, transcoded_bytes)
    probe = ffprobe_json!(out_file)
    assert :compatible == VideoCompat.classify_probe(probe, "video/mp4")

    # 3. H.264 video in MKV container -> remuxes cleanly to compatible MP4.
    h264_mkv =
      make_video!(dir, "remux.mkv", "matroska", "libx264", "aac",
        pix_fmt: "yuv420p",
        size: "320x240"
      )

    assert {:ok, {:transcoded, remuxed_bytes}} =
             VideoCompat.ensure_playable(h264_mkv, "video/x-matroska", fn %{
                                                                            path: out_path,
                                                                            mime: "video/mp4"
                                                                          } ->
               {:ok, File.read!(out_path)}
             end)

    remux_file = Path.join(dir, "verified_remux.mp4")
    File.write!(remux_file, remuxed_bytes)
    assert :compatible == VideoCompat.classify_probe(ffprobe_json!(remux_file), "video/mp4")

    # 4. 1px narrow VP9 video -> scales up to 2px even width instead of failing with scale=0.
    narrow_webm = make_video!(dir, "narrow.webm", "webm", "libvpx-vp9", "libopus", size: "1x240")

    assert {:ok, {:transcoded, narrow_bytes}} =
             VideoCompat.ensure_playable(narrow_webm, "video/webm", fn %{
                                                                         path: out_path,
                                                                         mime: "video/mp4"
                                                                       } ->
               {:ok, File.read!(out_path)}
             end)

    narrow_out = Path.join(dir, "verified_narrow.mp4")
    File.write!(narrow_out, narrow_bytes)
    narrow_probe = ffprobe_json!(narrow_out)
    assert :compatible == VideoCompat.classify_probe(narrow_probe, "video/mp4")

    # 5. Lossless H.264 (High 4:4:4 Predictive with yuv420p) -> transcoded to High 8-bit.
    lossless_mp4 =
      make_video!(dir, "lossless.mp4", "mp4", "libx264", "aac",
        pix_fmt: "yuv420p",
        size: "160x120",
        extra_vargs: ["-crf", "0"]
      )

    assert {:ok, {:transcoded, compat_from_lossless}} =
             VideoCompat.ensure_playable(lossless_mp4, "video/mp4", fn %{path: out_path} ->
               {:ok, File.read!(out_path)}
             end)

    lossless_out = Path.join(dir, "verified_lossless.mp4")
    File.write!(lossless_out, compat_from_lossless)
    assert :compatible == VideoCompat.classify_probe(ffprobe_json!(lossless_out), "video/mp4")

    # 6. MOV with H.264 + raw pcm_s16le audio -> remuxes video, re-encodes PCM to AAC (no ipcm).
    pcm_mov =
      make_video!(dir, "pcm.mov", "mov", "libx264", "pcm_s16le",
        pix_fmt: "yuv420p",
        size: "160x120"
      )

    assert {:ok, {:transcoded, aac_mp4}} =
             VideoCompat.ensure_playable(pcm_mov, "video/quicktime", fn %{path: out_path} ->
               {:ok, File.read!(out_path)}
             end)

    pcm_out = Path.join(dir, "verified_pcm.mp4")
    File.write!(pcm_out, aac_mp4)
    pcm_probe = ffprobe_json!(pcm_out)
    assert :compatible == VideoCompat.classify_probe(pcm_probe, "video/mp4")

    assert Enum.any?(pcm_probe["streams"], fn s ->
             s["codec_type"] == "audio" and s["codec_name"] == "aac"
           end)

    # 7. Audio-only MP4 with attached_pic cover art -> untouched (:no_video).
    cover_jpg = Path.join(dir, "cover.jpg")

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
          "color=c=blue:s=64x64:d=0.1",
          "-frames:v",
          "1",
          "-pix_fmt",
          "yuvj420p",
          cover_jpg
        ],
        stderr_to_stdout: true
      )

    audio_with_cover_path = Path.join(dir, "audio_cover.mp4")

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
          "sine=frequency=440:duration=1",
          "-i",
          cover_jpg,
          "-map",
          "0:a",
          "-map",
          "1:v",
          "-c:a",
          "aac",
          "-c:v",
          "copy",
          "-disposition:v:0",
          "attached_pic",
          "-f",
          "mp4",
          audio_with_cover_path
        ],
        stderr_to_stdout: true
      )

    assert {:ok, :unchanged} =
             VideoCompat.ensure_playable(File.read!(audio_with_cover_path), "video/mp4", fn _ ->
               flunk("audio with attached_pic must not be transcoded into a video")
             end)

    # 8. Dual-stream MP4 with attached_pic cover as stream 0 + real 5-frame yuv444p H.264 video as stream 1 ->
    # -map 0:V:0 skips attached_pic and preserves the real multi-frame video stream.
    cover_first_mp4 = Path.join(dir, "cover_first.mp4")

    {_, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-y",
          "-loglevel",
          "error",
          "-i",
          cover_jpg,
          "-f",
          "lavfi",
          "-i",
          "testsrc=duration=1:size=160x120:rate=5",
          "-map",
          "0:v:0",
          "-map",
          "1:v:0",
          "-c:v:0",
          "copy",
          "-disposition:v:0",
          "attached_pic",
          "-c:v:1",
          "libx264",
          "-pix_fmt",
          "yuv444p",
          "-f",
          "mp4",
          cover_first_mp4
        ],
        stderr_to_stdout: true
      )

    # Confirm the container carries both an attached_pic cover stream and a real video stream.
    cover_streams = ffprobe_json!(cover_first_mp4)["streams"]
    assert Enum.any?(cover_streams, &(get_in(&1, ["disposition", "attached_pic"]) == 1))
    assert Enum.any?(cover_streams, &(get_in(&1, ["disposition", "attached_pic"]) == 0))

    assert {:ok, {:transcoded, real_video_mp4}} =
             VideoCompat.ensure_playable(
               File.read!(cover_first_mp4),
               "video/mp4",
               fn %{path: out_path} -> {:ok, File.read!(out_path)} end
             )

    cover_first_out = Path.join(dir, "verified_cover_first.mp4")
    File.write!(cover_first_out, real_video_mp4)
    cover_out_probe = ffprobe_json!(cover_first_out)
    assert :compatible == VideoCompat.classify_probe(cover_out_probe, "video/mp4")

    refute Enum.any?(
             cover_out_probe["streams"],
             &(get_in(&1, ["disposition", "attached_pic"]) == 1)
           )

    {frames_str, 0} =
      System.cmd("ffprobe", [
        "-v",
        "error",
        "-count_frames",
        "-select_streams",
        "V:0",
        "-show_entries",
        "stream=nb_read_frames",
        "-of",
        "default=noprint_wrappers=1:nokey=1",
        cover_first_out
      ])

    assert String.to_integer(String.trim(frames_str)) >= 4

    # 9. Output hard cap via -fs (max_output_bytes + 1) rejects oversized output instead of truncating.
    assert {:error, :output_oversized} =
             VideoCompat.ensure_playable(
               vp8_webm,
               "video/webm",
               fn _ -> flunk("oversized output must not reach consumer") end,
               max_output_bytes: 1_024
             )
  end

  test "returns unified :video_compat_timeout deterministically on expired manual-clock deadline" do
    # Deterministic 0ms deadline via manual SystemsClock (no wall-clock race).
    SystemsClock.manual(epoch: ~U[2026-01-01 00:00:00Z])
    on_exit(&SystemsClock.reset/0)
    now_ms = SystemsClock.monotonic_time(:millisecond)

    assert {:error, :video_compat_timeout} =
             VideoCompat.ensure_playable("fake-video", "video/mp4", fn _ -> {:ok, :unused} end,
               ffprobe: "/bin/true",
               ffmpeg: "/bin/true",
               deadline_ms: now_ms
             )
  end

  test "returns unified :video_compat_timeout and kills stalled ffprobe subprocess" do
    # Real port timeout uses exec sleep so killing os_pid leaves no orphan child.
    dir = unique_temp_dir()
    on_exit(fn -> File.rm_rf(dir) end)

    slow_probe = Path.join(dir, "slow-ffprobe")
    File.write!(slow_probe, "#!/bin/sh\nexec sleep 60\n")
    File.chmod!(slow_probe, 0o700)

    assert {:error, :video_compat_timeout} =
             VideoCompat.ensure_playable("fake-video", "video/mp4", fn _ -> {:ok, :unused} end,
               ffprobe: slow_probe,
               ffmpeg: slow_probe,
               probe_timeout_ms: 50
             )
  end

  defp unique_temp_dir do
    dir =
      Path.join(
        System.tmp_dir!(),
        "salix-vcompat-test-#{Base.url_encode64(SystemsRuntime.Proc.random_bytes(12), padding: false)}"
      )

    File.mkdir_p!(dir)
    dir
  end

  defp make_video!(dir, filename, format, vcodec, acodec, opts) do
    path = Path.join(dir, filename)
    size = Keyword.get(opts, :size, "320x240")
    pix_fmt = Keyword.get(opts, :pix_fmt)
    extra_vargs = Keyword.get(opts, :extra_vargs, [])

    args =
      [
        "-y",
        "-loglevel",
        "error",
        "-f",
        "lavfi",
        "-i",
        "testsrc=duration=1:size=#{size}:rate=5",
        "-f",
        "lavfi",
        "-i",
        "sine=frequency=440:duration=1",
        "-c:v",
        vcodec
      ] ++
        if(pix_fmt, do: ["-pix_fmt", pix_fmt], else: []) ++
        extra_vargs ++
        ["-c:a", acodec, "-f", format, path]

    {_, 0} = System.cmd("ffmpeg", args, stderr_to_stdout: true)
    File.read!(path)
  end

  defp ffprobe_json!(path) do
    {json, 0} =
      System.cmd("ffprobe", [
        "-v",
        "error",
        "-show_entries",
        "format=format_name:stream=codec_type,codec_name,codec_tag_string,pix_fmt,profile,level:stream_disposition=attached_pic",
        "-of",
        "json",
        path
      ])

    Jason.decode!(json)
  end
end
