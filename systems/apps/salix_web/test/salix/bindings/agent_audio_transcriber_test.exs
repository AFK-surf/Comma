defmodule Salix.Bindings.AgentAudioTranscriberTest do
  use SystemsClock.Case, async: true

  alias Salix.Bindings.AgentAudioTranscriber

  defmodule RecordingTranscriber do
    def transcribe_audio_stream_with_metadata(cfg, stream, size, filename, prompt, opts \\ []) do
      received = Enum.reduce(stream, 0, &(byte_size(&1) + &2))

      SystemsRuntime.Proc.send(
        SystemsRuntime.Proc.self(),
        {:transcribed, received, size, filename, prompt}
      )

      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:asked, cfg, opts})

      {:ok,
       %{
         transcript: "[00:00:01] Speaker: streamed",
         duration_seconds: 11,
         chunks: [
           %{index: 0, offset_seconds: 0, transcript: "[00:00:01] Speaker: streamed"}
         ]
       }}
    end
  end

  test "streams a large normal workspace file into the shared transcriber" do
    size = 11 * 1024 * 1024

    stream_fun = fn %{agent_id: agent_id}, path ->
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:streamed, agent_id, path})

      stream =
        Stream.repeatedly(fn -> :binary.copy(<<0xA5>>, 256 * 1024) end)
        |> Stream.take(44)

      {:ok, stream, size}
    end

    assert {:ok, %{duration_seconds: 11}} =
             AgentAudioTranscriber.transcribe("agent-1", "/meetings/test/audio.ogg",
               config_fun: fn -> {:ok, %{}} end,
               stream_fun: stream_fun,
               transcriber: RecordingTranscriber
             )

    assert_received {:streamed, "agent-1", "/meetings/test/audio.ogg"}
    assert_received {:transcribed, ^size, ^size, "audio.ogg", _prompt}
  end

  # 2026-11-12: an 86-minute desktop meeting in Drive (31,793,612 bytes) was
  # refused twice: its Drive path was not accepted, and 30 MiB was the limit.
  test "transcribes a long Drive recording in place" do
    size = 31_793_612
    path = SalixAgent.DriveMount.prefix() <> "/Meetings/customer.m4a"

    stream_fun = fn _scope, ^path -> {:ok, [:binary.copy(<<0>>, size)], size} end

    assert {:ok, _} =
             AgentAudioTranscriber.transcribe("agent-1", path,
               config_fun: fn -> {:ok, %{}} end,
               stream_fun: stream_fun,
               transcriber: RecordingTranscriber
             )

    assert_received {:transcribed, ^size, ^size, "customer.m4a", _prompt}
  end

  test "refuses a recording over the size limit before reading it" do
    size = SalixLlm.AudioChunker.max_audio_bytes() + 1
    stream_fun = fn _scope, _path -> {:ok, [], size} end

    assert {:error, :asr_audio_too_large} =
             AgentAudioTranscriber.transcribe("agent-1", "/meetings/test/audio.ogg",
               config_fun: fn -> {:ok, %{}} end,
               stream_fun: stream_fun,
               transcriber: RecordingTranscriber
             )

    refute_received {:transcribed, _, _, _, _}
  end

  test "enforces a caller-supplied max_audio_bytes before reading and forwards audio bounds" do
    stream_fun = fn _scope, _path -> {:ok, ["audio"], 1_024} end

    assert {:error, :asr_audio_too_large} =
             AgentAudioTranscriber.transcribe("agent-1", "/wechat/attachments/voice.ogg",
               config_fun: fn -> {:ok, %{}} end,
               stream_fun: stream_fun,
               transcriber: RecordingTranscriber,
               max_audio_bytes: 512
             )

    refute_received {:transcribed, _, _, _, _}

    assert {:ok, _} =
             AgentAudioTranscriber.transcribe("agent-1", "/wechat/attachments/voice.ogg",
               config_fun: fn -> {:ok, %{}} end,
               stream_fun: stream_fun,
               transcriber: RecordingTranscriber,
               max_audio_bytes: 2_048,
               max_duration_seconds: 120,
               batch_timeout_ms: 45_000
             )

    assert_received {:asked, %{}, opts}
    assert opts[:voice] == true
    assert opts[:max_audio_bytes] == 2_048
    assert opts[:max_duration_seconds] == 120
    assert opts[:batch_timeout_ms] == 45_000
  end

  # 2026-10-29: the recording ASR wrote "Steel.fall" and "Cloud Code" and took
  # names addressed in speech for speakers.
  test "a meeting recording asks for the meeting's own spellings, and no others" do
    stream_fun = fn _scope, _path -> {:ok, ["audio"], 5} end

    assert {:ok, _} =
             AgentAudioTranscriber.transcribe("agent-1", "/meetings/test/audio.ogg",
               config_fun: fn -> {:ok, %{}} end,
               stream_fun: stream_fun,
               transcriber: RecordingTranscriber,
               terms: ["JINFEI YANG", "Zijian Zuo", " ", "CFT", "JINFEI YANG"]
             )

    assert_received {:transcribed, 5, 5, "audio.ogg", prompt}

    for term <- ["JINFEI YANG", "Zijian Zuo", "CFT"] do
      assert length(Regex.scan(~r/#{Regex.escape(term)}/, prompt)) == 1
    end

    refute prompt =~ ~r/,\s*,/
    # Every customer's meetings go through it, so it names no product itself.
    refute prompt =~ "still.fail"
  end

  # 2026-11-10: a desktop recording wrote the team's people and products by
  # sound ("金飞" for Jimmfly, "Steeltoe" for still.fail).
  test "a desktop recording asks for its Group glossary's names and corrects only the text" do
    stream_fun = fn _scope, _path -> {:ok, ["audio"], 5} end

    glossary_fun = fn "group-1", "tenant-1" ->
      {["still.fail", "Jimmfly"], [{"Speaker", "Talker"}]}
    end

    assert {:ok, result} =
             AgentAudioTranscriber.transcribe("agent-1", "/meetings/test/audio.ogg",
               config_fun: fn -> {:ok, %{}} end,
               stream_fun: stream_fun,
               transcriber: RecordingTranscriber,
               glossary_of: {"group-1", "tenant-1"},
               glossary_fun: glossary_fun
             )

    assert_received {:transcribed, 5, 5, "audio.ogg", prompt}
    assert prompt =~ "still.fail, Jimmfly"
    assert result.transcript == "[00:00:01] Talker: streamed"
    assert [%{transcript: "[00:00:01] Speaker: streamed"}] = result.chunks
  end

  # Spoken Mandarin came back in traditional characters for a zh-CN user
  # (Cue #5141); the audio does not decide the script, the person's locale does.
  test "a desktop recording writes Chinese in the script of the person's locale" do
    stream_fun = fn _scope, _path -> {:ok, ["audio"], 5} end

    prompt_for = fn locale ->
      assert {:ok, _} =
               AgentAudioTranscriber.transcribe("agent-1", "/meetings/test/audio.ogg",
                 config_fun: fn -> {:ok, %{}} end,
                 stream_fun: stream_fun,
                 transcriber: RecordingTranscriber,
                 glossary_of: {"group-1", "tenant-1"},
                 glossary_fun: fn _group, _tenant -> {[], []} end,
                 locale: locale
               )

      assert_received {:transcribed, 5, 5, "audio.ogg", prompt}
      prompt
    end

    zh_tw = prompt_for.("zh-TW")
    zh_hant = prompt_for.("zh-Hant")
    zh_cn = prompt_for.("zh_CN")
    zh_hans = prompt_for.("zh-Hans")
    en_us = prompt_for.("en-US")

    assert zh_tw == zh_hant
    assert zh_cn == zh_hans
    assert zh_tw != zh_cn
    assert zh_tw != en_us
    assert zh_cn != en_us
    assert zh_tw =~ ~r/traditional/i
    assert zh_cn =~ ~r/simplified/i
    refute en_us =~ ~r/(simplified|traditional)/i
  end

  test "a desktop recording whose glossary cannot be read is still transcribed" do
    stream_fun = fn _scope, _path -> {:ok, ["audio"], 5} end

    assert {:ok, %{transcript: "[00:00:01] Speaker: streamed"}} =
             AgentAudioTranscriber.transcribe("agent-1", "/meetings/test/audio.ogg",
               config_fun: fn -> {:ok, %{}} end,
               stream_fun: stream_fun,
               transcriber: RecordingTranscriber,
               glossary_of: {"group-1", "tenant-1"},
               glossary_fun: fn _group, _tenant -> raise "control db unavailable" end
             )

    assert_received {:transcribed, 5, 5, "audio.ogg", prompt}

    assert {:ok, _} =
             AgentAudioTranscriber.transcribe("agent-1", "/meetings/test/audio.ogg",
               config_fun: fn -> {:ok, %{}} end,
               stream_fun: stream_fun,
               transcriber: RecordingTranscriber,
               glossary_of: {"group-1", "tenant-1"},
               glossary_fun: fn _group, _tenant -> {["still.fail", "Jimmfly"], []} end
             )

    assert_received {:transcribed, 5, 5, "audio.ogg", glossary_prompt}
    assert prompt != glossary_prompt
    refute prompt =~ "still.fail"
  end

  test "rejects paths outside the normal agent-visible workspace" do
    opts = [config_fun: fn -> {:ok, %{}} end]

    assert {:error, :audio_path_not_absolute} =
             AgentAudioTranscriber.transcribe("agent-1", "relative.ogg", opts)

    assert {:error, :audio_path_not_visible} =
             AgentAudioTranscriber.transcribe(
               "agent-1",
               "/.runtime/compaction-recovery.md",
               opts
             )
  end

  test "a billed ASR route only exposes the model covered by its hold" do
    cfg = %{"model" => "primary", "provider" => "openai", "fallback_model" => "unpriced-backup"}

    opts = [
      config_fun: fn -> {:ok, cfg} end,
      stream_fun: fn _, _ -> {:ok, ["audio"], 5} end,
      transcriber: RecordingTranscriber
    ]

    assert {:ok, _} =
             AgentAudioTranscriber.transcribe(
               "agent-1",
               "/recording.m4a",
               [media_billing_context: %{agent_id: "agent-1"}] ++ opts
             )

    assert_received {:asked, %{"model" => "primary"} = billed_cfg, billed_opts}
    refute Map.has_key?(billed_cfg, "fallback_model")
    assert is_function(billed_opts[:around_transcription], 2)

    assert {:ok, _} =
             AgentAudioTranscriber.transcribe_upload(["audio"], 5, "dictation.m4a",
               config_fun: opts[:config_fun],
               transcriber: RecordingTranscriber,
               purpose: :dictation
             )

    assert_received {:asked, %{"fallback_model" => "unpriced-backup"}, dictation_opts}
    refute Keyword.has_key?(dictation_opts, :around_transcription)
  end

  test "Quick Chat's words are asked for as dictation, quickly, not as timed speaker lines" do
    upload = fn opts ->
      AgentAudioTranscriber.transcribe_upload(
        ["M4A"],
        3,
        "recording.m4a",
        [config_fun: fn -> {:ok, %{}} end, transcriber: RecordingTranscriber] ++ opts
      )
    end

    assert {:ok, _} = upload.([])
    assert_received {:transcribed, 3, 3, "recording.m4a", recording_prompt}
    # A meeting recording keeps the tier's own settings and is cut at pauses.
    assert_received {:asked, %{}, [voice: true]}
    assert {:ok, _} = upload.(purpose: :dictation)
    assert_received {:transcribed, 3, 3, "recording.m4a", dictation_prompt}
    refute dictation_prompt == recording_prompt
    # A person waits for dictation: short reasoning, a request asked again, a bound under 10 s.
    assert_received {:asked, %{"reasoning_effort" => "low"}, opts}
    assert is_function(opts[:transcribe_fun], 4)
    assert opts[:batch_timeout_ms] < 10_000
    # Audio without speech is told from speech before the model is asked.
    assert opts[:voice]
  end

  defmodule DictationTranscriber do
    # The words it answers come in the test's configuration.
    def transcribe_audio_stream_with_metadata(cfg, stream, size, filename, _prompt, _opts) do
      [wav] = Enum.to_list(stream)
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:wav, wav, size, filename})
      {:ok, %{transcript: cfg["transcript"], duration_seconds: 1, chunks: []}}
    end
  end

  defp dictate(pcm, transcript) do
    AgentAudioTranscriber.transcribe_dictation(pcm,
      config_fun: fn -> {:ok, %{"transcript" => transcript}} end,
      transcriber: DictationTranscriber
    )
  end

  test "a live dictation segment goes as WAV of whole MP3 frames, and its words come back" do
    pcm = :binary.copy(<<1_000::signed-little-16>>, 16_000)
    assert {:ok, "明日の会議を予約して"} = dictate(pcm, "明日の会議を予約して")

    assert_received {:wav,
                     <<"RIFF", _::binary-size(4), "WAVE", _::binary-size(24), "data",
                       data_size::little-32, data::binary>> = wav, size, "dictation.wav"}

    assert size == byte_size(wav) and data_size == byte_size(data)
    assert binary_part(data, 0, byte_size(pcm)) == pcm
    assert rem(div(data_size, 2), 1_152) == 0
  end

  @tag :ffmpeg
  test "dictation without a voiced sound is not asked, and words its speech cannot hold are dropped" do
    test = SystemsRuntime.Proc.self()

    dictate = fn pcm, answer ->
      AgentAudioTranscriber.transcribe_dictation(pcm,
        config_fun: fn -> {:ok, %{}} end,
        transcribe_fun: fn _cfg, _audio, "mp3", _prompt ->
          SystemsRuntime.Proc.send(test, :asked)
          {:ok, answer}
        end
      )
    end

    made_up =
      "Help me update my project schedule on Notion and check for new notifications on GitHub."

    # Three seconds of a quiet room: the model, which would make a request up, is not asked.
    quiet = :binary.copy(<<20::signed-little-16>>, 48_000)
    assert {:error, :asr_empty_transcript} = dictate.(quiet, made_up)
    refute_received :asked

    # A second of speech, then two of silence, which hold no words.
    pcm = :binary.copy(<<1_000::signed-little-16>>, 16_000) <> :binary.copy(<<0, 0>>, 32_000)
    assert {:error, :asr_empty_transcript} = dictate.(pcm, made_up)
    assert_received :asked

    assert {:error, :asr_empty_transcript} =
             dictate.(pcm, "帮我把 Comma 那个群里的消息转发到 Slack 的通知频道里面去。")

    assert {:ok, "好的，谢谢"} = dictate.(pcm, "好的，谢谢")
  end

  test "classifies Drive refusal strings into bounded atoms for ASR failure logs" do
    stream_fun = fn _scope, _path ->
      {:error, "the Comma Drive is temporarily unavailable; try again in a minute"}
    end

    assert {:error, :drive_temporarily_unavailable} =
             AgentAudioTranscriber.transcribe("agent-1", "/drive/recording/2026-12-02/call.m4a",
               config_fun: fn -> {:ok, %{}} end,
               stream_fun: stream_fun,
               transcriber: RecordingTranscriber
             )

    too_large_fun = fn _scope, _path -> {:error, :too_large} end

    assert {:error, :asr_audio_too_large} =
             AgentAudioTranscriber.transcribe("agent-1", "/drive/recording/2026-12-02/huge.m4a",
               config_fun: fn -> {:ok, %{}} end,
               stream_fun: too_large_fun,
               transcriber: RecordingTranscriber
             )
  end

  defmodule UploadHoldBilling do
    def acquire(request) do
      owner = SystemsRuntime.fetch_env!(:salix_web, :upload_hold_observer)
      SystemsRuntime.Proc.send(owner, {:upload_hold_acquire, request})

      case SystemsRuntime.get_env(:salix_web, :upload_hold_mode, :ok) do
        :ok -> {:ok, %{owner: owner, key: request.idempotency_key}}
        {:error, reason} -> {:error, reason}
      end
    end

    def settle(job, seconds) do
      SystemsRuntime.Proc.send(job.owner, {:upload_hold_settle, job.key, seconds})
      :ok
    end

    def fail(job) do
      SystemsRuntime.Proc.send(job.owner, {:upload_hold_fail, job.key})
      :ok
    end
  end

  defmodule UploadHoldTranscriber do
    def transcribe_audio_stream_with_metadata(_cfg, stream, size, filename, _prompt, opts) do
      run = fn -> opts[:transcribe_fun].(stream, size, filename) end

      case opts[:around_transcription] do
        nil -> run.()
        around -> around.(7, run)
      end
    end
  end

  test "transcribe_upload without admit_media performs atomic acquire -> transcribe -> settle/fail" do
    SystemsRuntime.Test.put_env(:salix_web, :upload_hold_observer, SystemsRuntime.Proc.self())
    SystemsRuntime.Test.put_env(:salix_web, :upload_hold_mode, :ok)
    SystemsRuntime.Test.put_env(:salix_agent, :media_billing_mod, UploadHoldBilling)

    billing_ctx = %{
      agent_id: "agent-1",
      session_id: "monoid_link_meeting:call-1",
      tool_call_id: "seg:call-1:0",
      billing_context: %{"billing_account_id" => "acct-1"}
    }

    wav = AgentAudioTranscriber.pcm_to_wav(:binary.copy(<<0>>, 16_000 * 2))

    # Success settles exact duration
    assert {:ok, %{transcript: "hi"}} =
             AgentAudioTranscriber.transcribe_upload([wav], byte_size(wav), "seg.wav",
               purpose: :recording,
               media_billing_context: billing_ctx,
               config_fun: fn -> {:ok, %{"provider" => "gemini", "model" => "m"}} end,
               transcriber: UploadHoldTranscriber,
               transcribe_fun: fn _s, _sz, _fn -> {:ok, %{transcript: "hi"}} end
             )

    assert_received {:upload_hold_acquire, %{billing_account_id: "acct-1", quantity: 7}}
    assert_received {:upload_hold_settle, _k, 7}
    refute_received {:upload_hold_fail, _}

    # Failure releases hold without settling
    assert {:error, :boom} =
             AgentAudioTranscriber.transcribe_upload([wav], byte_size(wav), "seg.wav",
               purpose: :recording,
               media_billing_context: billing_ctx,
               config_fun: fn -> {:ok, %{"provider" => "gemini", "model" => "m"}} end,
               transcriber: UploadHoldTranscriber,
               transcribe_fun: fn _s, _sz, _fn -> {:error, :boom} end
             )

    assert_received {:upload_hold_acquire, _}
    assert_received {:upload_hold_fail, _}
    refute_received {:upload_hold_settle, _, _}

    # Insufficient credits fails closed before calling transcribe_fun
    SystemsRuntime.Test.put_env(:salix_web, :upload_hold_mode, {:error, :insufficient_credits})

    assert {:error, {:asr_billing, :insufficient_credits}} =
             AgentAudioTranscriber.transcribe_upload([wav], byte_size(wav), "seg.wav",
               purpose: :recording,
               media_billing_context: billing_ctx,
               config_fun: fn -> {:ok, %{"provider" => "gemini", "model" => "m"}} end,
               transcriber: UploadHoldTranscriber,
               transcribe_fun: fn _s, _sz, _fn -> flunk("must not transcribe") end
             )

    assert_received {:upload_hold_acquire, _}
    refute_received {:upload_hold_settle, _, _}
  end

  test "purpose: :meeting_segment enforces billing, 0.4s voiced floor, 10s timeout, and plain-text prompt" do
    test_pid = SystemsRuntime.Proc.self()
    SystemsRuntime.Test.put_env(:salix_web, :upload_hold_observer, test_pid)
    SystemsRuntime.Test.put_env(:salix_web, :upload_hold_mode, :ok)
    SystemsRuntime.Test.put_env(:salix_agent, :media_billing_mod, UploadHoldBilling)

    defmodule SegmentOptsTranscriber do
      def transcribe_audio_stream_with_metadata(cfg, _stream, _size, _filename, prompt, opts) do
        SystemsRuntime.Proc.send(
          SystemsRuntime.fetch_env!(:salix_web, :upload_hold_observer),
          {:segment_opts, cfg, prompt, opts}
        )

        run = fn -> {:ok, %{transcript: "纯正文结果"}} end
        opts[:around_transcription].(2, run)
      end
    end

    billing_ctx = %{
      agent_id: "agent-1",
      session_id: "monoid_link_meeting:call-seg",
      tool_call_id: "seg:call-seg:inst1:0",
      billing_context: %{"billing_account_id" => "acct-seg"}
    }

    wav = AgentAudioTranscriber.pcm_to_wav(:binary.copy(<<0>>, 16_000))

    assert {:ok, %{transcript: "纯正文结果"}} =
             AgentAudioTranscriber.transcribe_upload([wav], byte_size(wav), "seg.wav",
               purpose: :meeting_segment,
               media_billing_context: billing_ctx,
               config_fun: fn -> {:ok, %{"provider" => "gemini", "model" => "m"}} end,
               transcriber: SegmentOptsTranscriber
             )

    assert_received {:segment_opts, cfg, prompt, opts}
    assert cfg["reasoning_effort"] == "low"
    assert is_function(opts[:transcribe_fun], 4)
    assert opts[:voice] == true
    assert opts[:min_voiced_seconds] == 0.4
    assert opts[:strict_word_budget] == false
    assert opts[:batch_timeout_ms] == 40_000
    assert prompt =~ "do NOT include [MM:SS] timestamps"
    assert prompt =~ "Speaker: or Unknown:"
    assert_received {:upload_hold_acquire, %{billing_account_id: "acct-seg", quantity: 2}}
    assert_received {:upload_hold_settle, _key, 2}
    refute_received {:upload_hold_fail, _}
  end
end
