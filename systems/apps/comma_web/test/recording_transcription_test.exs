defmodule CommaWeb.RecordingTranscriptionTest do
  use SystemsClock.Case, async: false
  import Plug.Test
  import Plug.Conn

  defmodule UploadTranscriber do
    def transcribe_audio_stream_with_metadata(_config, stream, size, filename, _prompt, opts) do
      run = fn -> opts[:transcribe_fun].(stream, size, filename) end

      case opts[:around_transcription] do
        nil -> run.()
        around -> around.(840, run)
      end
    end
  end

  defmodule Billing do
    def acquire(request) do
      observer = SystemsRuntime.fetch_env!(:comma_web, :recording_test_observer)
      send(observer, {:hold, request})

      case SystemsRuntime.get_env(:comma_web, :recording_test_billing_error) do
        nil -> {:ok, %{observer: observer}}
        reason -> {:error, reason}
      end
    end

    def settle(job, seconds) do
      send(job.observer, {:settled, seconds})
      :ok
    end

    def fail(job) do
      send(job.observer, :released)
      :ok
    end
  end

  setup do
    owner = SystemsRuntime.Proc.self()
    SystemsRuntime.Test.put_env(:comma_web, :recording_test_observer, owner)
    SystemsRuntime.Test.put_env(:salix_agent, :media_billing_mod, Billing)
    id = {__MODULE__, SystemsRuntime.Proc.make_ref()}

    :ok =
      SystemsRuntime.Telemetry.attach(
        id,
        [:salix, :operation, :stop],
        fn _event, measurements, metadata, _ ->
          if SystemsRuntime.Proc.self() == owner and
               metadata.operation in ["meeting_asr", "dictation_asr"] do
            SystemsRuntime.Proc.send(owner, {:asr_observed, measurements, metadata})
          end
        end,
        nil
      )

    failure_id = {__MODULE__, :failure, SystemsRuntime.Proc.make_ref()}

    :ok =
      SystemsRuntime.Telemetry.attach(
        failure_id,
        [:salix, :asr, :failure],
        fn _event, _measurements, metadata, _ ->
          if SystemsRuntime.Proc.self() == owner,
            do: SystemsRuntime.Proc.send(owner, {:asr_failed, metadata})
        end,
        nil
      )

    on_exit(fn ->
      SystemsRuntime.Telemetry.detach(id)
      SystemsRuntime.Telemetry.detach(failure_id)
    end)
  end

  test "streams an uploaded M4A into the shared ASR boundary and returns text with source timing" do
    owner = SystemsRuntime.Proc.self()

    result = %{
      transcript: "[00:01] Speaker: 会议开始。",
      duration_seconds: 840,
      chunks: [%{index: 0, offset_seconds: 0, transcript: "[00:01] Speaker: 会议开始。"}]
    }

    request =
      conn(:post, "/v1/comma/me/recordings/transcribe?purpose=recording", "M4A fixture")
      |> put_req_header("content-type", "audio/mp4")

    response =
      call(request, fn stream, size, filename ->
        SystemsRuntime.Proc.send(owner, {:upload, Enum.join(stream), size, filename})
        {:ok, result}
      end)

    assert_received {:hold,
                     %{
                       billing_account_id: "personal-account",
                       resource_kind: "audio",
                       component: "model_seconds",
                       meter_unit: "second",
                       quantity: 840
                     }}

    assert_received {:upload, "M4A fixture", 11, "recording.m4a"}
    assert_received {:settled, 840}
    refute_received :released
    assert response.status == 200
    assert response.resp_body =~ "event: transcription"
    assert response.resp_body =~ Jason.encode!(%{status: "ready", result: result})
    assert_received {:asr_observed, %{duration: duration}, %{surface: "comma", outcome: "ok"}}
    assert duration >= 0
    refute_received {:asr_observed, _, _}
  end

  test "a dictation upload is observed apart from meeting recordings" do
    request =
      conn(:post, "/v1/comma/me/recordings/transcribe?purpose=dictation", wav(120))
      |> put_req_header("content-type", "audio/mp4")

    response =
      call(request, fn _, _, _ ->
        {:ok, %{transcript: "把 GitHub 上的评论总结一下", duration_seconds: 3, chunks: []}}
      end)

    assert response.resp_body =~ "把 GitHub 上的评论总结一下"
    refute_received {:hold, _}
    # The request observes its outcome before it answers.
    assert_received {:asr_observed, _, %{operation: "dictation_asr", outcome: "ok"}}
    refute_received {:asr_observed, _, _}
  end

  test "a failed recording logs and counts why, while the client sees one sentence" do
    request =
      conn(:post, "/v1/comma/me/recordings/transcribe", "M4A")
      |> put_req_header("content-type", "audio/mp4")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        response =
          call(request, fn _, _, _ ->
            {:error,
             {:asr_chunk_failed, 2, {:asr_incomplete_transcript, "content_filter: OTHER"}}}
          end)

        assert response.resp_body =~ "Transcription failed. The audio remains in Drive."
      end)

    assert log =~
             "recording transcription failed: source=recording_upload " <>
               "reason=asr_chunk_failed index=2 cause=asr_incomplete_transcript_content_filter: OTHER"

    assert_received {:hold, %{quantity: 840}}
    assert_received :released
    refute_received {:settled, _}
    assert_received {:asr_failed, %{operation: "recording_upload", reason: "content_filter"}}
    assert_received {:asr_observed, _, %{operation: "meeting_asr", outcome: "error"}}
  end

  test "a transcriber that raises is logged by its exception, not swallowed" do
    request =
      conn(:post, "/v1/comma/me/recordings/transcribe?purpose=dictation", wav(1))
      |> put_req_header("content-type", "audio/mp4")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        call(request, fn _, _, _ -> raise ArgumentError, "private detail" end)
      end)

    assert log =~ "recording transcription failed: source=dictation reason=ArgumentError"
    refute log =~ "private detail"
    assert_received {:asr_failed, %{operation: "dictation", reason: "other"}}
  end

  test "dictation rejects audio longer than 120 seconds before starting ASR" do
    request =
      conn(:post, "/v1/comma/me/recordings/transcribe?purpose=dictation", wav(120, 128))
      |> put_req_header("content-type", "audio/mp4")

    response = call(request, fn _, _, _ -> flunk("ASR must not start") end)
    assert response.status == 422
    assert response.resp_body =~ "120 seconds"
    refute_received {:hold, _}
  end

  test "an unknown purpose still requires recording credits" do
    SystemsRuntime.Test.put_env(:comma_web, :recording_test_billing_error, :insufficient_credits)

    request =
      conn(:post, "/v1/comma/me/recordings/transcribe?purpose=other", "M4A")
      |> put_req_header("content-type", "audio/mp4")

    response = call(request, fn _, _, _ -> flunk("ASR must not start") end)
    assert response.resp_body =~ "Insufficient credits"
    assert_received {:hold, %{quantity: 840}}
    refute_received {:settled, _}
  end

  test "an SSE timeout stops transcription and releases the hold" do
    SystemsClock.manual(drive: true, scope: ["Elixir.CommaWeb.RecordingTranscription"])
    on_exit(&SystemsClock.reset/0)

    request =
      conn(:post, "/v1/comma/me/recordings/transcribe", "M4A")
      |> put_req_header("content-type", "audio/mp4")

    response =
      call(
        request,
        fn _, _, _ ->
          receive do
            :finish -> flunk("the worker must be stopped before it finishes")
          end
        end,
        timeout_ms: 100
      )

    assert response.resp_body =~ "Transcription timed out"
    assert_received {:hold, %{quantity: 840}}
    assert_received :released
    refute_received :released
    refute_received {:settled, _}
  end

  defp call(request, transcribe, opts \\ []) do
    defaults = [
      user: %{"id" => "user"},
      list_workspaces: fn "user", %{} ->
        {:ok,
         [
           %{
             "kind" => "standard",
             "billing_account_id" => "personal-account",
             "router_agent_id" => "router"
           }
         ]}
      end,
      upload_opts: [
        config_fun: fn -> {:ok, %{"provider" => "gemini", "model" => "gemini-3.8-flash"}} end,
        transcriber: UploadTranscriber,
        transcribe_fun: transcribe
      ]
    ]

    CommaWeb.RecordingTranscription.call(request, Keyword.merge(defaults, opts))
  end

  defp wav(seconds, extra_samples \\ 0) do
    rate = 8_000
    size = (seconds * rate + extra_samples) * 2

    <<"RIFF", size + 36::little-32, "WAVE", "fmt ", 16::little-32, 1::little-16, 1::little-16,
      rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data", size::little-32>> <>
      :binary.copy(<<0>>, size)
  end
end
