defmodule SalixAgent.Tools.Media do
  @moduledoc "Agent-facing image, video, and audio tools."

  require Logger

  alias SalixAgent.{
    AudioTranscriber,
    DriveMount,
    FileBackend,
    HostedModelPolicy,
    MediaBilling,
    MediaResolver,
    RuntimeFiles,
    SkillProjection
  }

  @image_desc """
  Generate or edit an image using the agent template's configured image model and save it into the agent-visible filesystem. Platform-paid output must use a workspace path.

  Params: prompt (required), input_image_paths (optional array of absolute visible file paths), output_path (absolute visible file path; defaults to /artifacts/generated-image-<id>.jpg), size, aspect_ratio, quality, format, image_size.
  """

  @video_desc """
  Generate a video using the agent template's configured video model and save it into the agent-visible filesystem. Platform-paid output must use a workspace path.

  Params: prompt (required unless input_image_paths is provided), input_image_paths (optional one or two absolute visible file paths), output_path (absolute visible file path; defaults to /artifacts/generated-video-<id>.mp4), resolution, ratio, duration, seed, generate_audio, watermark.
  """

  alias SalixMedia.{HTTP, ImageGen, VideoGen}
  alias SalixStore.Blob

  @image_timeout_ms 120_000
  @video_timeout_ms 600_000
  @max_video_bytes 1024 * 1024 * 1024

  @router_max_audio_duration_seconds 120
  @router_max_audio_bytes 25 * 1024 * 1024
  @router_audio_batch_timeout_ms 45_000
  @router_audio_dispatch_timeout_ms @router_audio_batch_timeout_ms + 15_000

  @audio_transcribe_desc """
  Transcribe an audio or video file from the current agent-visible workspace and save the complete transcript as a text artifact.

  Params: path (required absolute visible file path, workspace or Drive, at most 256 MiB and 4 hours on Workers; on a Router, direct transcription is limited to short voice messages of at most 120 seconds and 25 MiB), output_path (optional absolute .txt artifact path), locale (optional app locale of the person the transcript is for, such as zh-CN; chooses the Chinese script).

  On a Router, call audio.transcribe directly only for short voice messages. For longer audio, recordings, or if direct transcription reports the Router limit was exceeded, delegate transcription to a Salix Worker Task with im_api.internal.task.create (runs_on {"kind":"salix"}), pass the audio path, acknowledge the user, and end the turn so other conversations are not blocked.

  For video download and transcription requests, the Router delegates a Task to a Worker. The Worker completes these steps:
  1. Download the media in an authorized execution environment that permits file reads.
  2. Use env.copy to import the media into its own VFS.
  3. Call audio.transcribe with that VFS path after the copy succeeds.
  4. Attach the transcript as a file block in a Task Message.

  For Slack files, im_api.slack.fetch_file downloads directly into the calling Worker VFS and returns vfs_path. Use an existing VFS file directly when available.

  The Router reads the exact result Message with im_api.internal.read_conversation. It uses the returned reader-local attachment path to deliver the transcript to the original destination. For Slack, use im_api.slack.upload_file with that path and the original channel/thread. If an existing provider participant already delivers the attachment there, avoid duplicate delivery. A Slack Task card alone does not deliver the file.

  Audio the transcription model declines appears in the transcript as a "(Not transcribed: ...)" line with its time range; the rest is transcribed. With output_path, a .json sidecar preserves complete ASR chunks and the source path. For immutable meeting attachments, reuse the same source and output_path on retries. The tool reuses the committed transcript without another ASR request. Use a new output_path for changed source bytes. The result reports transcript_path, metadata_path, source duration, and chunk count. A file without recognizable speech returns speech_detected false and writes no transcript.
  """

  @normal_auto_wait_seconds SalixAgent.Tools.AsyncPolicy.normal_tool_auto_wait_seconds()
  @image_auto_wait_seconds 60
  @video_auto_wait_seconds 120
  @client_error_statuses [400, 413, 415, 422]
  @video_stream_chunk_bytes 262_144

  @spec defs() :: [
          {String.t(), String.t(), (map(), map() -> term()), pos_integer()}
          | {String.t(), String.t(), (map(), map() -> term()), pos_integer(), keyword()}
        ]
  def defs do
    [
      {"image.generate", String.trim(@image_desc), &__MODULE__.generate_image/2,
       @image_auto_wait_seconds},
      {"video.generate", String.trim(@video_desc), &__MODULE__.generate_video/2,
       @video_auto_wait_seconds},
      {"audio.transcribe", String.trim(@audio_transcribe_desc), &__MODULE__.transcribe_audio/2,
       @normal_auto_wait_seconds, safety: "write"}
    ]
  end

  def generate_image(args, ctx) do
    prompt = args |> arg("prompt") |> String.trim()
    if prompt == "", do: raise("prompt is required")

    output =
      output_path(first_arg(args, ["output_path", "path"]), "/artifacts/generated-image-", ".jpg")

    reject_runtime_output!(output)

    maybe_mark_task_image_generation(ctx)

    cfg = hosted_config!(ctx, "image_config")
    require_workspace_output!(cfg, output)
    enforce_proactive_image_gate!(ctx, cfg)

    quality =
      media_tier!(cfg, blank_nil(arg(args, "quality")), "quality", ~w(low medium high), "medium")

    inputs = read_input_images(ctx, args["input_image_paths"] || args[:input_image_paths] || [])

    opts =
      [
        config: cfg,
        size: blank_nil(arg(args, "size")),
        aspect_ratio: blank_nil(arg(args, "aspect_ratio")),
        quality: quality,
        format: blank_nil(first_arg(args, ["format"]) || "jpeg"),
        image_size: blank_nil(arg(args, "image_size")),
        input_images: inputs
      ]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    subscription? = match?(%{"provider_config" => %{"account_pool" => "codex"}}, cfg)

    job = acquire_media!(ctx, cfg, "image", "image:#{quality}", "image", 1, @image_timeout_ms)

    finish_media!(job, fn ->
      result =
        if subscription? do
          SalixAgent.LLM.generate_image(prompt, opts, ctx)
        else
          ImageGen.generate_bytes(
            prompt,
            Keyword.merge(opts,
              stream_url: true,
              retry: false,
              return_error_body: true,
              max_response_bytes: 2 * Blob.max_bytes()
            )
          )
        end

      case result do
        {:ok, %{url: url}} when job == :exempt ->
          {"[Generated image available at: #{url}]", 1}

        {:ok, result} ->
          mime = result[:mime_type] || result["mime_type"] || mime_for_image_path(output)
          output = ensure_ext(output, image_ext(mime))
          {write_result(ctx, "image", output, cfg, prompt, result, Blob.max_bytes()), 1}

        {:error, {:http, status, body} = reason} when status in @client_error_statuses ->
          unless subscription?, do: report_media_refusal(cfg, reason)

          if billing_or_quota_refusal?(status, body) do
            raise "image generation failed"
          else
            raise "image generation failed: #{safe_client_error_message(body, status)}"
          end

        {:error, %{"status" => status, "body" => body} = meta}
        when status in @client_error_statuses ->
          if subscription_quota_or_billing_error?(meta) or billing_or_quota_refusal?(status, body) do
            raise "Codex image generation failed. Check the template's subscription accounts and quota."
          else
            raise "image generation failed: #{safe_client_error_message(body, status)}"
          end

        {:error, reason} ->
          unless subscription?, do: report_media_refusal(cfg, reason)

          if subscription?,
            do:
              raise(
                "Codex image generation failed. Check the template's subscription accounts and quota."
              ),
            else: raise("image generation failed")
      end
    end)
  end

  def generate_video(args, ctx) do
    input_paths = args["input_image_paths"] || args[:input_image_paths] || []
    prompt = args |> arg("prompt") |> String.trim()
    if prompt == "" and input_paths == [], do: raise("prompt is required")
    unless is_list(input_paths), do: raise("input_image_paths must be an array")

    if length(input_paths) > 2,
      do: raise("at most two input images are supported (first frame, last frame)")

    output =
      output_path(first_arg(args, ["output_path", "path"]), "/artifacts/generated-video-", ".mp4")

    reject_runtime_output!(output)

    cfg = hosted_config!(ctx, "video_config")
    require_workspace_output!(cfg, output)

    resolution =
      media_tier!(
        cfg,
        blank_nil(arg(args, "resolution")),
        "resolution",
        ~w(480p 720p 1080p),
        "720p"
      )

    inputs = read_input_images(ctx, input_paths)

    opts =
      [
        config: cfg,
        resolution: resolution,
        ratio: blank_nil(arg(args, "ratio")),
        duration: int_or_nil(args["duration"] || args[:duration]),
        seed: int_or_nil(args["seed"] || args[:seed]),
        generate_audio: bool_or_nil(args["generate_audio"] || args[:generate_audio]),
        watermark: bool_or_nil(args["watermark"] || args[:watermark]),
        input_images: inputs
      ]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    duration = opts[:duration] || 5
    unless duration > 0, do: raise("video duration must be positive")
    opts = Keyword.put(opts, :duration, duration)

    job =
      acquire_media!(
        ctx,
        cfg,
        "video",
        "video_second:#{resolution}",
        "second",
        duration,
        @video_timeout_ms
      )

    async? = VideoGen.asynchronous?(opts)

    result =
      if async? do
        generate_async_video(job, prompt, opts)
      else
        protect_media!(job, fn ->
          VideoGen.generate(
            prompt,
            Keyword.merge(opts,
              retry: false,
              return_error_body: true,
              max_response_bytes: 2 * Blob.max_bytes()
            )
          )
        end)
      end

    case result do
      {:pending, _reason} ->
        raise "video generation status is temporarily unavailable"

      {:ok, %{url: url}} when job == :exempt and not async? ->
        "[Generated video available at: #{url}]"

      {:ok, video} ->
        actual = video[:duration] || duration

        if not (is_integer(actual) and actual > 0 and actual <= duration) do
          MediaBilling.fail(job)
          raise "video provider returned a duration outside the requested limit"
        end

        output = ensure_ext(output, ".mp4")

        prepare = fn ->
          {write_result(ctx, "video", output, cfg, prompt, video, @max_video_bytes), actual}
        end

        if async?, do: settle_media!(job, prepare), else: finish_media!(job, prepare)

      {:error, {:http, status, body} = reason} when status in @client_error_statuses ->
        MediaBilling.fail(job)
        report_media_refusal(cfg, reason)

        if billing_or_quota_refusal?(status, body) do
          raise "video generation failed"
        else
          raise "video generation failed: #{safe_client_error_message(body, status)}"
        end

      {:error, {:http, status, _body} = reason} when status in 400..499 ->
        MediaBilling.fail(job)
        report_media_refusal(cfg, reason)
        raise "video generation failed"

      {:error, _reason} ->
        MediaBilling.fail(job)
        raise "video generation failed"
    end
  end

  defp generate_async_video(%{provider_job_id: id} = job, _prompt, opts) when is_binary(id) do
    poll_video(job, id, opts, video_poll_deadline())
  end

  defp generate_async_video(job, prompt, opts) do
    case VideoGen.submit(prompt, Keyword.merge(opts, receive_timeout: 30_000, retry: false)) do
      {:ok, %{provider_task_id: id}} ->
        poll_video(job, id, opts, video_poll_deadline())

      {:error, {:http, status, _}} = error when status in 400..499 ->
        error

      {:error, {:provider, _}} = error ->
        error

      {:error, reason} ->
        {:pending, reason}
    end
  end

  defp video_poll_deadline, do: SystemsClock.monotonic_time(:millisecond) + @video_timeout_ms

  defp poll_video(job, id, opts, deadline) do
    with :ok <- MediaBilling.submitted(job, id) do
      case VideoGen.status(id, Keyword.put(opts, :receive_timeout, 15_000)) do
        {:succeeded, result} ->
          {:ok, result}

        {:failed, reason} ->
          {:error, reason}

        status ->
          if SystemsClock.monotonic_time(:millisecond) + VideoGen.poll_interval_ms() >= deadline do
            {:pending, status}
          else
            SystemsClock.sleep(VideoGen.poll_interval_ms())
            poll_video(job, id, opts, deadline)
          end
      end
    else
      {:error, _} = error -> {:pending, error}
    end
  end

  defp media_tier!(cfg, value, name, allowed, default) do
    if MediaBilling.tenant_funded?(cfg) do
      value
    else
      tier = String.downcase(value || default)

      unless tier in allowed do
        raise "platform-paid #{name} must be one of: #{Enum.join(allowed, ", ")}"
      end

      tier
    end
  end

  defp acquire_media!(ctx, cfg, kind, component, unit, quantity, timeout_ms) do
    case MediaBilling.acquire(ctx, cfg, kind, component, unit, quantity, timeout_ms) do
      {:ok, %{idempotent: true, status: "submitted"} = job} -> job
      {:ok, %{idempotent: true}} -> raise "media tool call has already been started"
      {:ok, job} -> job
      {:error, :missing_pricing} -> raise "platform #{kind} pricing is unavailable for this model"
      {:error, :insufficient_credits} -> raise "insufficient credits for #{kind} generation"
      {:error, _} -> raise "platform #{kind} billing is unavailable"
    end
  end

  defp finish_media!(job, generate) do
    protect_media!(job, fn -> settle_media!(job, generate) end)
  end

  defp settle_media!(job, generate) do
    {result, quantity} = generate.()

    case MediaBilling.settle(job, quantity) do
      :ok -> result
      {:error, _} -> raise "media billing settlement failed"
    end
  end

  defp protect_media!(job, run) do
    run.()
  catch
    kind, reason ->
      MediaBilling.fail(job)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  def transcribe_audio(args, ctx) do
    path = args |> arg("path") |> to_string() |> String.trim()
    validate_audio_source!(path)

    output = blank_nil(arg(args, "output_path"))

    if output do
      validate_audio_path!(output)
      unless String.ends_with?(output, ".txt"), do: raise("output_path must end in .txt")
      reject_runtime_output!(output)
    end

    case cached_transcript(ctx, path, output) do
      {:ok, content} -> {content, []}
      :missing -> transcribe_audio_source(ctx, path, output, blank_nil(arg(args, "locale")))
    end
  end

  @doc false
  def router_short_audio_only?(ctx) when is_map(ctx) do
    Map.get(ctx, :role) in ["router", :router] and
      get_in(ctx, [:tool_disclosure, "guest_policy"]) != "restricted"
  end

  def router_short_audio_only?(_ctx), do: false

  @doc false
  def router_audio_dispatch_timeout_ms, do: @router_audio_dispatch_timeout_ms

  defp transcribe_audio_source(ctx, path, output, locale) do
    router_limited? = router_short_audio_only?(ctx)

    opts =
      [media_billing_context: ctx] ++
        glossary_opts(ctx) ++
        if(locale, do: [locale: locale], else: []) ++
        router_audio_opts(router_limited?)

    case AudioTranscriber.transcribe(ctx.agent_id, path, opts) do
      {:ok,
       %{
         transcript: transcript,
         duration_seconds: duration_seconds,
         chunks: chunks,
         media_job: job
       }}
      when is_binary(transcript) and transcript != "" and is_integer(duration_seconds) and
             duration_seconds > 0 and is_list(chunks) and
             (job == :exempt or is_map_key(job, :id)) ->
        finish_media!(job, fn ->
          if (job != :exempt and output) && not FileBackend.normal_path?(output) do
            raise "paid media output must use a workspace path"
          end

          {write_transcript_result(ctx, path, transcript, duration_seconds, chunks, output),
           duration_seconds}
        end)

      {:ok, %{media_job: %{id: _} = job}} ->
        MediaBilling.fail(job)
        raise "audio transcription failed"

      {:ok, _invalid_result} ->
        raise "audio transcription did not return a billing result"

      {:error, {:asr_billing, :missing_pricing}} ->
        raise "platform audio pricing is unavailable for this model"

      {:error, {:asr_billing, :insufficient_credits}} ->
        raise "insufficient credits for audio transcription"

      {:error, {:asr_billing, _}} ->
        raise "platform audio billing is unavailable"

      {:error, :asr_not_configured} ->
        raise "audio transcription is not configured"

      {:error, :not_found} ->
        raise "audio file not found"

      {:error, :asr_audio_empty} ->
        raise "audio file is empty"

      {:error, {:asr_audio_too_long, _actual_seconds, max_seconds}} when router_limited? ->
        raise router_delegation_message("duration limit (#{max_seconds}s)")

      {:error, :asr_audio_too_large} when router_limited? ->
        raise router_delegation_message(
                "size limit (#{div(@router_max_audio_bytes, 1024 * 1024)} MiB)"
              )

      {:error, :asr_audio_too_large} ->
        raise "audio file exceeds the supported size"

      # A silent recording (a clip with only background sound) is an answer,
      # not a failure: no transcript artifact is written.
      {:error, :asr_empty_transcript} ->
        {Jason.encode!(%{"source_path" => path, "speech_detected" => false}), []}

      {:error, :asr_declined} ->
        log_transcription_failure(ctx, :asr_declined)
        raise "the transcription model declined all of this audio"

      {:error, reason} when reason in [:asr_batch_timeout, :ffmpeg_timeout, :ffprobe_timeout] ->
        log_transcription_failure(ctx, reason)

        if router_limited? do
          raise router_timeout_delegation_message()
        else
          raise "audio transcription timed out"
        end

      {:error, reason} ->
        log_transcription_failure(ctx, reason)
        raise "audio transcription failed"
    end
  end

  defp maybe_mark_task_image_generation(ctx) when is_map(ctx) do
    group_id = Map.get(ctx, :group_id) || Map.get(ctx, "group_id")
    conv_id = resolve_task_conversation_id(ctx)
    mod = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)

    if is_binary(group_id) and group_id != "" and is_binary(conv_id) and conv_id != "" and
         is_atom(mod) and not is_nil(mod) and
         function_exported?(mod, :mark_task_image_generation, 2) do
      try do
        mod.mark_task_image_generation(group_id, conv_id)
      catch
        _, _ -> :ok
      end
    end

    :ok
  end

  defp maybe_mark_task_image_generation(_ctx), do: :ok

  defp resolve_task_conversation_id(ctx) when is_map(ctx) do
    case Map.get(ctx, :task_conversation_id) || Map.get(ctx, "task_conversation_id") do
      id when is_binary(id) and id != "" ->
        id

      _ ->
        role = Map.get(ctx, :role) || Map.get(ctx, "role")

        # Never backfill a Task from a Router/delegator tool call (e.g. a mixed batch
        # containing a Home image request and a code Task report).
        if role in ["router", :router, "delegator", :delegator] do
          nil
        else
          raw = Map.get(ctx, :trusted_origins) || Map.get(ctx, "trusted_origins") || []
          origins = if is_map(raw), do: Map.values(raw), else: List.wrap(raw)

          scoped =
            origins
            |> Enum.filter(&is_map/1)
            |> Enum.map(fn o ->
              {
                Map.get(o, "conversation_kind") || Map.get(o, :conversation_kind),
                Map.get(o, "conversation_id") || Map.get(o, :conversation_id)
              }
            end)
            |> Enum.filter(fn {_kind, id} -> is_binary(id) and id != "" end)
            |> Enum.uniq()

          case scoped do
            [{"agent_task", single}] -> single
            _ -> nil
          end
        end
    end
  end

  defp router_audio_opts(true) do
    [
      max_duration_seconds: @router_max_audio_duration_seconds,
      max_audio_bytes: @router_max_audio_bytes,
      batch_timeout_ms: @router_audio_batch_timeout_ms
    ]
  end

  defp router_audio_opts(false), do: []

  defp router_delegation_message(limit_label) do
    ~s[audio exceeds the Router direct transcription #{limit_label} and would block other conversations. ] <>
      ~s[Delegate transcription to a Worker Task with im_api.internal.task.create (runs_on {"kind":"salix"}) ] <>
      ~s[passing this file path, acknowledge the user, and end the turn.]
  end

  defp router_timeout_delegation_message do
    ~s[audio transcription timed out on the Router. ] <>
      ~s[Delegate transcription to a Worker Task with im_api.internal.task.create (runs_on {"kind":"salix"}) ] <>
      ~s[passing this file path so other conversations are not blocked.]
  end

  # The Group's glossary spells the team's names in the transcript.
  defp glossary_opts(ctx) do
    case {Map.get(ctx, :group_id), Map.get(ctx, :tenant_id)} do
      {group, tenant} when is_binary(group) and group != "" and is_binary(tenant) ->
        [glossary_of: {group, tenant}]

      _ ->
        []
    end
  end

  # The agent sees one sentence; the log keeps which step failed (reading the
  # file, ffmpeg, a chunk's ASR request), never a path or provider text.
  defp log_transcription_failure(ctx, reason) do
    Logger.warning(
      "audio.transcribe failed: agent=#{ctx.agent_id} reason=#{AudioTranscriber.failure_reason(reason)}"
    )

    Salix.Telemetry.emit_asr_failure("audio_transcribe", reason)
  end

  # The source may be a Drive file: it is read in place, never copied first.
  defp validate_audio_source!(path) do
    if DriveMount.matches?(path), do: :ok, else: validate_audio_path!(path)
  end

  defp validate_audio_path!(path) do
    cond do
      path == "" -> raise "path is required"
      not String.starts_with?(path, "/") -> raise "path must be an absolute visible file path"
      not FileBackend.normal_path?(path) -> raise "path must be a normal visible file path"
      true -> :ok
    end
  end

  # This sidecar is a resumable output, not a security proof or a source freshness check.
  # Meeting attachments are immutable; generic callers must choose a new output for changed bytes.
  defp cached_transcript(_ctx, _source, nil), do: :missing

  defp cached_transcript(ctx, source, output) do
    case FileBackend.read(ctx, Path.rootname(output) <> ".json") do
      {:error, :not_found} ->
        :missing

      {:ok, body, _} ->
        with {:ok, %{"source_path" => ^source, "transcript_path" => ^output} = result} <-
               Jason.decode(body),
             {:ok, transcript, _} when byte_size(transcript) > 0 <- FileBackend.read(ctx, output) do
          {:ok, Jason.encode!(Map.drop(result, ["chunks", "calibration"]))}
        else
          _ ->
            raise "Saved transcript cannot be reused. Inspect the existing artifacts before retrying."
        end

      {:error, _} ->
        raise "Cannot read saved transcript. Retry when workspace storage is available."
    end
  end

  defp write_transcript_result(ctx, source_path, transcript, duration_seconds, chunks, requested) do
    output =
      requested ||
        "/artifacts/transcripts/audio-transcript-" <>
          Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive])) <> ".txt"

    result = %{
      "source_path" => source_path,
      "transcript_path" => output,
      "duration_seconds" => duration_seconds,
      "chunk_count" => length(chunks)
    }

    with {:ok, event} <- FileBackend.prepare_write(ctx, output, transcript) do
      if requested do
        metadata_path = Path.rootname(output) <> ".json"
        result = Map.put(result, "metadata_path", metadata_path)

        metadata =
          result
          |> Map.put("chunks", chunks)
          |> Map.put("calibration", %{
            "status" => "unavailable",
            "reason" => "No independent captions were supplied to audio.transcribe."
          })

        case FileBackend.prepare_write(ctx, metadata_path, Jason.encode!(metadata)) do
          {:ok, metadata_event} -> {Jason.encode!(result), [event, metadata_event]}
          {:error, _} -> raise "write audio transcript metadata failed"
        end
      else
        {Jason.encode!(result), [event]}
      end
    else
      {:error, :too_large} -> raise "audio transcript exceeds the workspace file size limit"
      {:error, _} -> raise "write audio transcript failed"
    end
  end

  defp hosted_config!(ctx, key) do
    case HostedModelPolicy.for_agent(ctx.agent_id) do
      {:ok, policy} ->
        cfg = config!(ctx, key, policy)

        cond do
          MediaResolver.generation_configured?(cfg) and
              (cfg["credential_scope"] == "tenant" or
                 HostedModelPolicy.allows_config?(policy, cfg)) ->
            cfg

          HostedModelPolicy.restricted?(policy) ->
            raise not_in_plan(key)

          true ->
            raise "#{key} is not configured for this agent"
        end

      {:error, _reason} ->
        raise "the plan's models could not be read; try again later"
    end
  end

  defp not_in_plan("video_config"),
    do: "video generation is not included in your plan"

  defp not_in_plan(_key),
    do:
      "image generation is not included in your plan; connect your own Codex subscription to generate images"

  # Generation on the platform's media credentials stops for every member
  # when that account runs out or its key is rejected; a Tenant's own key is
  # theirs.
  defp report_media_refusal(%{"credential_scope" => "tenant"}, _reason), do: :ok

  defp report_media_refusal(_cfg, {:http, status, body}),
    do: SalixAgent.PlatformServiceAccount.report("media", status, body)

  defp report_media_refusal(_cfg, _reason), do: :ok

  defp config!(ctx, key, policy) do
    case MediaResolver.resolve(ctx.agent_id) do
      {:ok, nil} ->
        %{}

      {:ok, media} ->
        media[key] || %{}

      {:error, reason} ->
        if HostedModelPolicy.restricted?(policy),
          do: raise(not_in_plan(key)),
          else: raise("resolve media config failed: #{inspect(reason)}")
    end
  end

  defp enforce_proactive_image_gate!(ctx, cfg) when is_map(ctx) and is_map(cfg) do
    origins = trusted_origins(ctx)
    proactive_handoff? = Enum.any?(origins, &proactive_handoff_origin?/1)

    human_turn? =
      Enum.any?(origins, fn origin ->
        not proactive_handoff_origin?(origin) and SalixAgent.Principal.human_authored?(origin)
      end)

    if proactive_handoff? and not human_turn? and not proactive_image_approved?(origins, cfg) do
      raise "proactive image generation is not enabled for tenant subscription pools"
    end

    :ok
  end

  defp enforce_proactive_image_gate!(_ctx, _cfg), do: :ok

  defp trusted_origins(ctx) when is_map(ctx) do
    raw = Map.get(ctx, :trusted_origins) || Map.get(ctx, "trusted_origins") || []

    raw
    |> then(fn
      map when is_map(map) -> Map.values(map)
      other -> List.wrap(other)
    end)
    |> Enum.filter(&is_map/1)
  end

  defp proactive_handoff_origin?(origin) when is_map(origin) do
    Map.get(origin, "proactive_handoff") == true or Map.get(origin, :proactive_handoff) == true
  end

  defp proactive_image_allowed_origin?(origin) when is_map(origin) do
    Map.get(origin, "proactive_image_allowed") == true or
      Map.get(origin, :proactive_image_allowed) == true
  end

  defp proactive_image_approved?(origins, cfg) when is_map(cfg) do
    cfg["credential_scope"] == "platform" or
      (get_in(cfg, ["provider_config", "account_pool"]) == "codex" and
         SalixAgent.AccountPool.platform_route?(cfg)) or
      cfg["proactive_image_enabled"] == true or
      get_in(cfg, ["provider_config", "proactive_image_enabled"]) == true or
      Enum.any?(origins, &proactive_image_allowed_origin?/1)
  end

  defp read_input_images(ctx, paths) when is_list(paths) do
    Enum.map(paths, fn raw ->
      path = raw |> to_string() |> String.trim()

      unless String.starts_with?(path, "/"),
        do: raise("input image path must be an absolute visible file path")

      case FileBackend.read(ctx, path) do
        {:ok, bytes, false} ->
          %{
            data: bytes,
            mime_type: mime_for_image_path(path),
            filename: Path.basename(path),
            size: byte_size(bytes)
          }

        {:ok, _bytes, true} ->
          raise "input image is too large"

        {:error, :not_found} ->
          raise "input image not found"

        {:error, reason} ->
          raise "read input image failed: #{inspect(reason)}"
      end
    end)
  end

  defp read_input_images(_ctx, _), do: raise("input_image_paths must be an array")

  defp write_result(ctx, kind, path, cfg, prompt, result, max_bytes) do
    stream =
      case result do
        %{url: url} ->
          HTTP.download_stream(url, max_bytes: max_bytes)

        %{bytes: bytes} when byte_size(bytes) <= max_bytes ->
          chunk_binary(bytes, @video_stream_chunk_bytes)

        %{b64: b64} when byte_size(b64) <= 4 * div(max_bytes + 2, 3) ->
          bytes = decode_b64!(b64, "#{kind} generation failed")
          if byte_size(bytes) > max_bytes, do: raise("generated #{kind} exceeds the size limit")
          chunk_binary(bytes, @video_stream_chunk_bytes)

        _ ->
          raise "generated #{kind} exceeds the size limit"
      end

    case FileBackend.prepare_write_stream(ctx, path, stream) do
      {:ok, event} ->
        model = cfg["model"] || cfg[:model] || ""
        size = if event, do: ", #{event["size"]} bytes", else: ""
        text = "[Generated #{kind}: #{path}#{size}, model: #{model}]"
        text = append_revised_prompt(text, result)
        {text <> "\nGeneration prompt: " <> prompt, List.wrap(event)}

      {:error, :too_large} ->
        raise "generated #{kind} exceeds the size limit"

      {:error, _reason} ->
        raise "write generated #{kind} failed"
    end
  rescue
    _ in HTTP.DownloadError -> raise "download generated #{kind} failed"
  end

  defp chunk_binary(bytes, chunk_size) when is_binary(bytes) and chunk_size > 0 do
    Stream.unfold(0, fn offset ->
      remaining = byte_size(bytes) - offset

      if remaining <= 0 do
        nil
      else
        len = min(remaining, chunk_size)
        {binary_part(bytes, offset, len), offset + len}
      end
    end)
  end

  defp append_revised_prompt(text, result) do
    revised = result[:revised_prompt] || result["revised_prompt"] || ""

    if String.trim(to_string(revised)) == "",
      do: text,
      else: text <> "\nRevised prompt: " <> String.trim(to_string(revised))
  end

  defp output_path(path, prefix, ext) do
    path = to_string(path || "") |> String.trim()

    cond do
      path == "" ->
        prefix <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive])) <> ext

      String.starts_with?(path, "/") ->
        path

      true ->
        raise("output_path must be an absolute visible file path")
    end
  end

  defp require_workspace_output!(cfg, path) do
    unless FileBackend.normal_path?(path) or MediaBilling.tenant_funded?(cfg) do
      raise "paid media output must use a workspace path"
    end
  end

  defp reject_runtime_output!(path) do
    if RuntimeFiles.matches?(path) and not SkillProjection.matches?(path),
      do: raise("#{RuntimeFiles.prefix()} is read-only")
  end

  defp ensure_ext(path, ""), do: path
  defp ensure_ext(path, ext), do: if(Path.extname(path) == "", do: path <> ext, else: path)

  defp decode_b64!(b64, error) do
    case Base.decode64(b64) do
      {:ok, bytes} -> bytes
      :error -> raise error
    end
  end

  defp image_ext("image/png"), do: ".png"
  defp image_ext("image/webp"), do: ".webp"
  defp image_ext(_), do: ".jpg"

  defp mime_for_image_path(path) do
    case String.downcase(Path.extname(path)) do
      ".png" -> "image/png"
      ".gif" -> "image/gif"
      ".webp" -> "image/webp"
      _ -> "image/jpeg"
    end
  end

  defp subscription_quota_or_billing_error?(meta) when is_map(meta) do
    meta["error_class"] == "billing_unavailable" or
      SalixAgent.LLM.Error.provider_quota_exhausted?(meta)
  end

  defp billing_or_quota_refusal?(status, body) do
    case SalixAgent.PlatformServiceAccount.reason(status, body) do
      nil ->
        case extract_error_fields(body) do
          {code, _param, _msg}
          when code in [
                 "insufficient_quota",
                 "billing_hard_limit_reached",
                 "billing_not_active",
                 "account_deactivated",
                 "quota_exceeded"
               ] ->
            true

          _ ->
            false
        end

      _ ->
        true
    end
  end

  # Closed-allowlist local error mapping: never echoes arbitrary upstream text,
  # keys, URLs, or prompts back to the model or user.
  defp safe_client_error_message(:redacted, status), do: "request rejected (HTTP #{status})"

  defp safe_client_error_message(_body, 413),
    do: "input payload too large (HTTP 413); reduce input image size"

  defp safe_client_error_message(_body, 415),
    do: "unsupported input media type (HTTP 415); use PNG, JPEG, or WebP"

  defp safe_client_error_message(body, status) do
    {code, param, msg} = extract_error_fields(body)
    lower_msg = String.downcase(msg || "")

    cond do
      code in ["content_policy_violation", "moderation_blocked", "safety_violation"] or
        String.contains?(lower_msg, "safety system") or
          String.contains?(lower_msg, "content policy") ->
        "request blocked by provider content policy (HTTP #{status}); revise the prompt rather than retrying unchanged"

      param == "size" or code in ["invalid_size"] or String.contains?(lower_msg, "size") or
        String.contains?(lower_msg, "aspect ratio") or
          String.contains?(lower_msg, "multiple of 16") ->
        "invalid image dimensions or aspect ratio (HTTP #{status}); adjust size/aspect_ratio and retry"

      param in ["output_format", "format", "image", "images"] or
        code in ["invalid_image_format", "invalid_image"] or
          String.contains?(lower_msg, "image format") ->
        "invalid input image or output format (HTTP #{status}); check format and input image encoding"

      param in ["duration", "resolution", "ratio"] ->
        "invalid parameter '#{param}' (HTTP #{status}); use a supported value"

      param in ["prompt", "quality", "background", "n", "model"] ->
        "invalid parameter '#{param}' (HTTP #{status}); adjust the parameter before retrying"

      code == "invalid_value" ->
        "invalid request parameter (HTTP #{status}); check size, format, and prompt arguments"

      true ->
        "request rejected (HTTP #{status})"
    end
  end

  defp extract_error_fields(%{"error" => %{} = err}) do
    {
      normalize_error_field(err["code"] || err["type"]),
      normalize_error_field(err["param"]),
      if(is_binary(err["message"]), do: err["message"], else: nil)
    }
  end

  defp extract_error_fields(%{"message" => msg} = map) when is_binary(msg) do
    {
      normalize_error_field(map["code"] || map["type"]),
      normalize_error_field(map["param"]),
      msg
    }
  end

  defp extract_error_fields(body) when is_binary(body) do
    trimmed = String.trim(body)

    if String.starts_with?(trimmed, "{") do
      case Jason.decode(trimmed) do
        {:ok, decoded} when is_map(decoded) -> extract_error_fields(decoded)
        _ -> {nil, nil, nil}
      end
    else
      {nil, nil, nil}
    end
  end

  defp extract_error_fields(_), do: {nil, nil, nil}

  defp normalize_error_field(val) when is_binary(val) do
    val |> String.trim() |> String.downcase()
  end

  defp normalize_error_field(_), do: nil

  defp blank_nil(v), do: if(String.trim(to_string(v || "")) == "", do: nil, else: to_string(v))
  defp int_or_nil(v) when is_integer(v), do: v
  defp int_or_nil(v) when is_binary(v), do: if(v == "", do: nil, else: String.to_integer(v))
  defp int_or_nil(_), do: nil
  defp bool_or_nil(v) when is_boolean(v), do: v
  defp bool_or_nil(_), do: nil

  defp arg(args, key), do: args[key] || args[String.to_atom(key)] || ""

  defp first_arg(args, keys) do
    Enum.find_value(keys, fn key ->
      value = arg(args, key) |> to_string() |> String.trim()
      if value == "", do: nil, else: value
    end)
  end
end
