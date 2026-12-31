defmodule CommaWeb.RecordingTranscription do
  @moduledoc """
  Authenticated recording uploads to the shared meeting ASR backend. With
  `?purpose=dictation` (Quick Chat's words) the transcript is plain text
  instead of timed speaker lines.
  """
  import Plug.Conn

  require Logger
  require SystemsClock

  alias Salix.Bindings.AgentAudioTranscriber
  alias SalixAgent.{AudioTranscriber, MediaBilling}
  alias SalixLlm.AudioChunker

  @max_bytes AudioChunker.max_audio_bytes()
  @dictation_max_seconds 120
  @timeout_ms 610_000

  def call(conn, opts \\ []) do
    conn = fetch_query_params(conn)
    purpose = if conn.query_params["purpose"] == "dictation", do: :dictation, else: :recording

    upload_id = Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)
    path = Path.join(System.tmp_dir!(), "comma-asr-#{upload_id}.m4a")

    try do
      with [type] <- get_req_header(conn, "content-type"),
           true <- type == "audio/mp4",
           {:ok, file} <- File.open(path, [:write, :binary, :exclusive]) do
        upload =
          try do
            read_upload(conn, file, 0)
          after
            File.close(file)
          end

        case upload do
          {:ok, conn, size} when size > 0 ->
            transcribe_upload(conn, path, size, purpose, upload_id, opts)

          {:ok, conn, 0} ->
            error(conn, 400, "The recording is empty.")

          {:error, conn, :too_large} ->
            error(conn, 413, "ASR accepts recordings up to 256 MiB. The audio remains in Drive.")

          {:error, conn, _} ->
            error(conn, 400, "The recording upload failed.")
        end
      else
        _ -> error(conn, 400, "Upload an M4A recording with content type audio/mp4.")
      end
    after
      File.rm(path)
    end
  end

  defp transcribe_upload(conn, path, size, purpose, upload_id, opts) do
    with :ok <- validate_duration(path, purpose),
         {:ok, billing} <- billing_context(purpose, upload_id, opts) do
      upload_opts =
        Keyword.merge(Keyword.get(opts, :upload_opts, []),
          purpose: purpose,
          media_billing_context: billing
        )

      run = fn admit ->
        AgentAudioTranscriber.transcribe_upload(
          File.stream!(path, 262_144, []),
          size,
          "recording.m4a",
          Keyword.put(upload_opts, :admit_media, admit)
        )
      end

      stream_result(conn, run, purpose, opts)
    else
      {:error, {:asr_audio_too_long, _, _}} ->
        error(conn, 422, "Dictation accepts recordings up to 120 seconds.")

      {:error, :billing_owner_missing} ->
        error(conn, 503, "Recording billing is unavailable.")

      {:error, :ffprobe_unavailable} ->
        error(conn, 503, "Recording transcription is unavailable.")

      {:error, _} when purpose == :dictation ->
        error(conn, 422, "Could not read the duration of the dictation audio.")
    end
  end

  defp validate_duration(path, :dictation),
    do: AudioChunker.validate_duration(path, @dictation_max_seconds)

  defp validate_duration(_path, :recording), do: :ok

  defp billing_context(:dictation, _upload_id, _opts), do: {:ok, nil}

  defp billing_context(:recording, upload_id, opts) do
    list = Keyword.get(opts, :list_workspaces, &Comma.Workspaces.list_for_user/2)

    with %{"id" => user_id} <- opts[:user],
         {:ok, workspaces} <- list.(user_id, opts[:session] || %{}),
         [%{"billing_account_id" => account_id, "router_agent_id" => router_id}] <-
           Enum.filter(workspaces, &(&1["kind"] in ["standard", "guest"])),
         true <- is_binary(account_id) and account_id != "",
         true <- is_binary(router_id) and router_id != "" do
      {:ok,
       %{
         agent_id: router_id,
         session_id: "recording_upload:" <> user_id,
         tool_call_id: upload_id,
         billing_context: %{"billing_account_id" => account_id}
       }}
    else
      _ -> {:error, :billing_owner_missing}
    end
  end

  defp read_upload(conn, file, size) do
    case read_body(conn, length: 262_144, read_length: 262_144, read_timeout: 15_000) do
      {status, bytes, conn} when status in [:ok, :more] ->
        size = size + byte_size(bytes)

        cond do
          size > @max_bytes -> {:error, conn, :too_large}
          IO.binwrite(file, bytes) != :ok -> {:error, conn, :write_failed}
          status == :ok -> {:ok, conn, size}
          true -> read_upload(conn, file, size)
        end

      {:error, reason} ->
        {:error, conn, reason}
    end
  end

  defp stream_result(conn, run, purpose, opts) do
    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("x-accel-buffering", "no")
      |> send_chunked(200)

    owner = SystemsRuntime.Proc.self()
    admission = SystemsRuntime.Proc.make_ref()

    task =
      SystemsRuntime.Task.async(fn ->
        try do
          run.(fn seconds, acquire ->
            worker = SystemsRuntime.Proc.self()
            SystemsRuntime.Proc.send(owner, {admission, worker, seconds, acquire})

            receive do
              {^admission, :admitted} -> :ok
            end
          end)
        rescue
          error -> {:error, error}
        catch
          _, _ -> {:error, :asr_failed}
        end
      end)

    started_at = SystemsClock.monotonic_time()

    deadline =
      SystemsClock.monotonic_time(:millisecond) + Keyword.get(opts, :timeout_ms, @timeout_ms)

    try do
      {conn, result} = await_result(conn, task, deadline, admission)
      observe_result(result, purpose, SystemsClock.monotonic_time() - started_at)

      case result do
        {:error, :unavailable} -> conn
        _ -> terminal(conn, payload(result))
      end
    after
      SystemsRuntime.Task.shutdown(task, :brutal_kill)
    end
  end

  defp await_result(conn, task, deadline, admission) do
    remaining = deadline - SystemsClock.monotonic_time(:millisecond)
    %Task{ref: ref, pid: worker} = task

    if remaining <= 0 do
      {conn, {:error, :timeout}}
    else
      SystemsClock.vreceive do
        {^ref, result} ->
          SystemsRuntime.Proc.demonitor(ref, [:flush])
          {conn, result}

        {:DOWN, ^ref, :process, ^worker, _reason} ->
          {conn, {:error, :asr_failed}}

        {^admission, ^worker, seconds, acquire} when is_reference(admission) ->
          transcribe_with_hold(conn, task, deadline, admission, seconds, acquire)
      after
        min(remaining, 15_000) ->
          case chunk(conn, ": transcribing\n\n") do
            {:ok, conn} -> await_result(conn, task, deadline, admission)
            {:error, _} -> {conn, {:error, :unavailable}}
          end
      end
    end
  end

  # The stream process owns the hold. It can stop the worker and close the
  # hold even if the worker dies before it can return a transcription result.
  defp transcribe_with_hold(conn, task, deadline, admission, seconds, acquire) do
    case acquire.() do
      {:ok, %{idempotent: true}} ->
        {conn, {:error, {:asr_billing, :already_started}}}

      {:ok, job} ->
        finish_held_transcription(conn, task, deadline, admission, job, seconds)

      {:error, reason} ->
        {conn, {:error, {:asr_billing, reason}}}
    end
  end

  defp finish_held_transcription(conn, task, deadline, admission, job, seconds) do
    SystemsRuntime.Proc.send(task.pid, {admission, :admitted})

    {conn, result} =
      try do
        await_result(conn, task, deadline, nil)
      after
        SystemsRuntime.Task.shutdown(task, :brutal_kill)
      end

    case result do
      {:ok, _} ->
        case MediaBilling.settle(job, seconds) do
          :ok ->
            {conn, result}

          {:error, reason} ->
            MediaBilling.fail(job)
            {conn, {:error, {:asr_billing, reason}}}
        end

      {:error, _} ->
        MediaBilling.fail(job)
        {conn, result}
    end
  catch
    kind, reason ->
      MediaBilling.fail(job)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp payload({:ok, result}), do: %{status: "ready", result: result}

  defp payload({:error, :asr_not_configured}),
    do: %{status: "error", reason: "Meeting ASR is not configured on the server."}

  defp payload({:error, {:asr_billing, :insufficient_credits}}),
    do: %{status: "error", reason: "Insufficient credits for recording transcription."}

  defp payload({:error, {:asr_billing, _}}),
    do: %{status: "error", reason: "Recording billing is unavailable."}

  defp payload({:error, :timeout}),
    do: %{status: "error", reason: "Transcription timed out. The audio remains in Drive."}

  defp payload(_),
    do: %{status: "error", reason: "Transcription failed. The audio remains in Drive."}

  defp observe_result(result, purpose, duration) do
    with {:error, reason} <- result do
      source = if purpose == :dictation, do: "dictation", else: "recording_upload"

      Logger.warning(
        "recording transcription failed: source=#{source} reason=#{AudioTranscriber.failure_reason(reason)}"
      )

      Salix.Telemetry.emit_asr_failure(source, reason)
    end

    Salix.Telemetry.emit_operation(
      "salix_meet",
      if(purpose == :dictation, do: "dictation_asr", else: "meeting_asr"),
      "comma",
      Salix.Bindings.MeetingSummary.asr_telemetry_outcome(result),
      duration
    )
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp terminal(conn, result) do
    case chunk(conn, "event: transcription\ndata: #{Jason.encode!(result)}\n\n") do
      {:ok, conn} -> conn
      {:error, _} -> conn
    end
  end

  defp error(conn, status, message) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: message}))
  end
end
