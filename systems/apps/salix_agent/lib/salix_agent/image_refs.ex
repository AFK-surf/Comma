defmodule SalixAgent.ImageRefs do
  @moduledoc """
  Resolve workspace and temporary device image blocks at LLM-request build time.

  An image reaches a model through the single verified-kernel source gate here
  (`Attachments.source` / `trusted_source_blocks/2`): only trusted tool outputs
  whose blocks are safe text or native `file_ref` blocks can be materialized,
  either into internal provider requests (`inline/2`, gated by
  `SalixAgent.MediaResolver.supports_images?/2`) or into transient MCP `image`
  content items for external runtimes (`resolve_mcp_content/3`). No untrusted
  producer can inject raw base64 or arbitrary paths as model image input.

  An inbound attachment is never model input. A user who sends a photo gets the
  same treatment as one who sends a PDF: the kernel presents the attachment
  here as a workspace file, and it is announced as a text note carrying its
  filename and VFS path. The agent then inspects it with its own tools —
  `fs.read_file`, which is where the image-capability decision lives and where
  a configured vision describer turns an image into text for a model that
  cannot see it.

  Reading an attachment is tool work, not context. Bytes the agent never asked
  for cost tokens on every later request in the session, and an image sent to a
  model that does not accept one produces a provider rejection that can only be
  classified by string-matching provider error prose.

  The journal keeps only the provider-neutral file reference. Raw bytes are
  materialized only in the outbound request, so session replay stays small and
  deterministic.
  """

  alias SalixAgent.{FileBackend, MediaResolver}
  alias SalixAgent.ImageRefs.ScreenshotCache

  # Anthropic's hard per-image cap is 5MB; use one cap across providers.
  @max_inline_bytes 5 * 1024 * 1024
  @max_preprime_bytes 512 * 1024
  @max_mcp_inline_image_bytes 7 * 1024 * 1024

  # Keep the outbound image set to formats accepted by both OpenAI Responses
  # and Anthropic. `SalixMedia.ImageInput` converts HEIC/HEIF, BMP, TIFF and AVIF
  # to JPEG. SVG is a common provider upload but is not a valid native image
  # input; it needs an explicit local conversion.
  @native_image_mimes MapSet.new(
                        ~w(image/png image/jpeg image/webp image/gif image/heic image/heif image/bmp image/x-ms-bmp image/tiff image/avif)
                      )
  @native_image_extensions %{
    ".png" => "image/png",
    ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".webp" => "image/webp",
    ".gif" => "image/gif",
    ".heic" => "image/heic",
    ".heif" => "image/heif",
    ".bmp" => "image/bmp",
    ".tif" => "image/tiff",
    ".tiff" => "image/tiff",
    ".avif" => "image/avif"
  }

  @doc "Inline activation-scoped native VFS blocks in request-bound messages."
  def inline(messages, ctx) do
    project(
      {:inline_attachments, messages,
       ctx[:attachment_after_message_id] || ctx["attachment_after_message_id"],
       ctx[:materialize_native_attachments] != false and
         ctx["materialize_native_attachments"] != false},
      ctx
    )
  end

  @doc false
  def trusted_source_blocks(message, ctx \\ %{}),
    do: project({:attachment_source, message}, ctx)

  defp project(args, ctx) do
    session = SalixVerifiedKernel.Session.open(%{__struct__: SalixAgent.InternalSession.State})
    SalixVerifiedKernel.Session.query(session, :provider_request_part, args, reader(ctx))
  end

  @doc false
  def reader(ctx) do
    fn
      {:request_image, block} ->
        resolve_block(block, ctx)

      {:request_result, seq} ->
        case ctx[:async_result_resolver] || ctx["async_result_resolver"] do
          resolver when is_function(resolver, 1) -> resolver.(seq)
          _ -> :error
        end
    end
  end

  # Only a tool read reaches here as an image — the kernel hands every inbound
  # attachment over as a file — so this is the last gate before bytes become
  # model input, and it is the capability one.
  defp resolve_block(
         %{"type" => "image", "file_ref" => %{"environment_id" => "vfs", "path" => path}} = block,
         ctx
       ) do
    if MediaResolver.supports_images?(ctx_agent_id(ctx), ctx) do
      resolve_image(block, path, ctx)
    else
      [workspace_note_block(block, path)]
    end
  end

  defp resolve_block(
         %{
           "type" => "image",
           "file_ref" => %{
             "device_id" => device,
             "environment_id" => environment,
             "path" => path
           }
         } = block,
         ctx
       )
       when is_binary(device) and device != "" and is_binary(environment) and
              environment not in ["", "vfs"] and is_binary(path) do
    if MediaResolver.supports_images?(ctx_agent_id(ctx), ctx) do
      # Each request of the reply inlines this screenshot again; the cache keeps
      # it the same in all of them, also after the device deletes it.
      ScreenshotCache.key(ctx, device, environment, path)
      |> ScreenshotCache.fetch(fn -> prepare_image(block, path, ctx) end)
      |> image_blocks(block, path)
    else
      [image_fallback_block(block, path, :unsupported_model)]
    end
  end

  # A document is never model input, and neither is an inbound attachment of
  # any type. Announce it and let the agent read it with the tools it already
  # has; no provider parses these bytes for us.
  defp resolve_block(%{"type" => "file"} = block, _ctx) do
    path = file_path(block)
    [workspace_note_block(block, path)]
  end

  defp resolve_block(block, _ctx), do: [block]

  defp resolve_image(block, path, ctx),
    do: block |> prepare_image(path, ctx) |> image_blocks(block, path)

  defp image_blocks({:ok, blocks}, _block, _path), do: blocks

  defp image_blocks({:error, reason}, block, path),
    do: [image_fallback_block(block, path, reason)]

  @doc """
  Materializes verified-kernel-trusted image blocks from a tool result into
  standard MCP `image` content items (`%{"type" => "image", "data" => base64,
  "mimeType" => mime}`) for external runtimes.

  Gated by `trusted_source_blocks/2` (`VerifiedKernel.Session.Attachments.source`),
  so only trusted image-producing tools with safe text / native `file_ref` blocks
  are materialized. Untrusted tools, raw inline `data`, arbitrary `path` fields,
  or JSON files that merely contain image-shaped objects return `:no_images`.
  Never invokes a server-side auxiliary vision describer.
  """
  @spec resolve_mcp_content(String.t(), term(), map()) :: {:ok, [map()]} | :no_images
  def resolve_mcp_content(tool_name, content, ctx)
      when is_binary(tool_name) and (is_binary(content) or is_list(content)) do
    case trusted_source_blocks(
           %{"role" => "tool", "tool_name" => tool_name, "content" => content},
           ctx
         ) do
      {:ok, blocks, _source} when is_list(blocks) ->
        resolve_mcp_blocks(blocks, ctx)

      _ ->
        :no_images
    end
  end

  def resolve_mcp_content(_tool_name, _content, _ctx), do: :no_images

  defp resolve_mcp_blocks(blocks, ctx) do
    if Enum.any?(blocks, &match?(%{"type" => "image"}, &1)) do
      {items_rev, _used} =
        Enum.reduce(blocks, {[], 0}, fn block, {acc, used} ->
          {items, next_used} = resolve_mcp_block(block, ctx, used)
          {Enum.reverse(items) ++ acc, next_used}
        end)

      {:ok, Enum.reverse(items_rev)}
    else
      :no_images
    end
  end

  defp resolve_mcp_block(%{"type" => type, "text" => text}, _ctx, used)
       when type in ["text", "input_text", "output_text"] and is_binary(text),
       do: {[%{"type" => "text", "text" => text}], used}

  defp resolve_mcp_block(
         %{"type" => "image", "file_ref" => %{"environment_id" => "vfs", "path" => path}} = block,
         ctx,
         used
       )
       when is_binary(path) do
    materialize_mcp_ref(block, path, ctx, used)
  end

  defp resolve_mcp_block(
         %{
           "type" => "image",
           "file_ref" => %{
             "device_id" => device,
             "environment_id" => env,
             "path" => path
           }
         } = block,
         ctx,
         used
       )
       when is_binary(device) and device != "" and is_binary(env) and env not in ["", "vfs"] and
              is_binary(path) do
    {item, next_used} = materialize_mcp_device_ref(block, device, env, path, ctx, used)
    {[item], next_used}
  end

  defp resolve_mcp_block(%{"type" => "image"} = block, _ctx, used),
    do: {[mcp_image_fallback_block(block, file_path(block), :unavailable)], used}

  defp resolve_mcp_block(other, _ctx, used) do
    text =
      case Jason.encode(other) do
        {:ok, encoded} -> encoded
        {:error, _} -> inspect(other)
      end

    {[%{"type" => "text", "text" => text}], used}
  end

  defp materialize_mcp_device_ref(block, device, env, path, ctx, used) do
    cached =
      ScreenshotCache.key(ctx, device, env, path)
      |> ScreenshotCache.fetch(fn -> prepare_image(block, path, ctx) end)

    case cached do
      {:ok, [%{"type" => "image_url", "image_url" => %{"url" => "data:" <> rest}}]} ->
        case String.split(rest, ";base64,", parts: 2) do
          [preview_mime, encoded] ->
            if used + byte_size(encoded) <= @max_mcp_inline_image_bytes do
              {%{"type" => "image", "data" => encoded, "mimeType" => preview_mime},
               used + byte_size(encoded)}
            else
              {mcp_image_fallback_block(block, path, :oversized), used}
            end

          _ ->
            {mcp_image_fallback_block(block, path, :unavailable), used}
        end

      {:error, reason} ->
        {mcp_image_fallback_block(block, path, reason), used}

      _ ->
        {mcp_image_fallback_block(block, path, :unavailable), used}
    end
  end

  defp materialize_mcp_ref(block, path, ctx, used) do
    case native_image_mime(block, path) do
      {:ok, _mime} ->
        case prepare_image_bytes(block, path, ctx) do
          {:ok, preview, preview_mime} ->
            encoded = Base.encode64(preview)

            if used + byte_size(encoded) <= @max_mcp_inline_image_bytes do
              {[%{"type" => "image", "data" => encoded, "mimeType" => preview_mime}],
               used + byte_size(encoded)}
            else
              {[mcp_image_fallback_block(block, path, :oversized)], used}
            end

          {:error, reason} ->
            {[mcp_image_fallback_block(block, path, reason)], used}
        end

      {:error, _} ->
        case native_video_mime(block, path) do
          {:ok, video_mime} ->
            materialize_mcp_video_ref(block, path, video_mime, ctx, used)

          {:error, reason} ->
            {[mcp_image_fallback_block(block, path, reason)], used}
        end
    end
  end

  defp materialize_mcp_video_ref(block, path, video_mime, ctx, used) do
    case prepare_video(path, video_mime, ctx) do
      {:ok, blocks} when is_list(blocks) and blocks != [] ->
        {items_rev, next_used} =
          Enum.reduce(blocks, {[], used}, fn
            %{"type" => "image_url", "image_url" => %{"url" => "data:" <> rest}}, {acc, cur} ->
              case String.split(rest, ";base64,", parts: 2) do
                [preview_mime, encoded]
                when cur + byte_size(encoded) <= @max_mcp_inline_image_bytes ->
                  item = %{"type" => "image", "data" => encoded, "mimeType" => preview_mime}
                  {[item | acc], cur + byte_size(encoded)}

                _ ->
                  {acc, cur}
              end

            _other, acc ->
              acc
          end)

        if items_rev == [] do
          {[mcp_image_fallback_block(block, path, :oversized)], used}
        else
          {Enum.reverse(items_rev), next_used}
        end

      {:error, reason} ->
        {[mcp_image_fallback_block(block, path, reason)], used}

      _ ->
        {[mcp_image_fallback_block(block, path, :unavailable)], used}
    end
  end

  defp mcp_image_fallback_block(block, path, :screenshot_expired),
    do: image_fallback_block(block, path, :screenshot_expired)

  defp mcp_image_fallback_block(block, path, reason) do
    reason_str = normalize_fallback_reason(reason)
    noun = if video_attachment?(block, path), do: "video", else: "image"

    location =
      if is_binary(get_in(block, ["file_ref", "device_id"])) and
           get_in(block, ["file_ref", "environment_id"]) != "vfs",
         do: "device screenshot",
         else: "VFS path"

    %{
      "type" => "text",
      "text" =>
        "[Attached #{noun} could not be included as native image input: " <>
          "#{file_name(block, path)} (#{location}: #{path}); reason=#{reason_str}. " <>
          if(location == "device screenshot",
            do: "Do not infer image contents. Capture again if you need the screen.]",
            else: "Report the failure explicitly; do not guess at its contents.]"
          )
    }
  end

  defp normalize_fallback_reason(:oversized), do: "oversized"
  defp normalize_fallback_reason(:unsupported_format), do: "unsupported_format"
  defp normalize_fallback_reason(:animated_gif), do: "animated_gif"
  defp normalize_fallback_reason(:no_video_stream), do: "no_video_stream"
  defp normalize_fallback_reason(:video_preview_timeout), do: "video_preview_timeout"
  defp normalize_fallback_reason(:video_preview_unavailable), do: "video_preview_unavailable"
  defp normalize_fallback_reason(:not_found), do: "not_found"
  defp normalize_fallback_reason(:device_unreachable), do: "device_unreachable"
  defp normalize_fallback_reason(:device_timeout), do: "device_timeout"
  defp normalize_fallback_reason(:device_read_failed), do: "device_read_failed"
  defp normalize_fallback_reason(:unsupported_model), do: "model_does_not_support_images"
  defp normalize_fallback_reason(_), do: "unavailable"

  @doc false
  def prime_vfs_video(ctx, path, fingerprint, frames)
      when is_binary(path) and not is_nil(fingerprint) and is_list(frames) and frames != [] do
    with key when not is_nil(key) <- ScreenshotCache.vfs_video_key(ctx, path, fingerprint) do
      ScreenshotCache.put(key, {:ok, encode_video_frame_blocks(frames)})
    else
      _ -> :ok
    end
  end

  def prime_vfs_video(_ctx, _path, _fingerprint, _frames), do: :ok

  @doc false
  def prime_device_screenshot(
        ctx,
        %{device_id: device, environment_id: env},
        %{"file_ref" => %{"path" => path}} = block,
        body
      )
      when is_binary(device) and device != "" and is_binary(env) and env not in ["", "vfs"] and
             is_binary(path) and is_binary(body) and byte_size(body) <= @max_preprime_bytes do
    with true <- MediaResolver.supports_images?(ctx_agent_id(ctx), ctx),
         key when not is_nil(key) <- ScreenshotCache.key(ctx, device, env, path),
         {:ok, preview, preview_mime} <- prepare_image_bytes_from_body(block, path, body) do
      ScreenshotCache.put(key, {:ok, encode_image_blocks(preview, preview_mime)})
    else
      _ -> :ok
    end
  end

  def prime_device_screenshot(_ctx, _target, _block, _body), do: :ok

  defp prepare_image(block, path, ctx) do
    case native_image_mime(block, path) do
      {:ok, _mime} ->
        with {:ok, preview, preview_mime} <- prepare_image_bytes(block, path, ctx) do
          {:ok, encode_image_blocks(preview, preview_mime)}
        end

      {:error, _} ->
        if vfs_block?(block) do
          case native_video_mime(block, path) do
            {:ok, video_mime} -> prepare_video(path, video_mime, ctx)
            {:error, reason} -> {:error, reason}
          end
        else
          {:error, :unsupported_format}
        end
    end
  end

  defp vfs_block?(%{"file_ref" => %{"environment_id" => "vfs"}}), do: true
  defp vfs_block?(_block), do: false

  defp prepare_video(path, video_mime, ctx) do
    case FileBackend.stat(ctx, path) do
      {:error, :not_found} ->
        {:error, :not_found}

      {:ok, meta} when is_map(meta) ->
        stat_key = ScreenshotCache.vfs_video_key(ctx, path, video_content_hash(meta))

        case ScreenshotCache.lookup(stat_key) do
          {:ok, cached} ->
            cached

          :miss ->
            extract_and_cache_video(ctx, path, video_mime)
        end

      _other ->
        extract_and_cache_video(ctx, path, video_mime)
    end
  end

  defp video_content_hash(meta) when is_map(meta) do
    hash = meta[:hash] || meta["hash"]
    if is_binary(hash) and byte_size(hash) == 64, do: hash, else: nil
  end

  defp extract_and_cache_video(ctx, path, video_mime) do
    max_bytes = SalixMedia.VideoInput.max_source_bytes()

    case FileBackend.stream_with_optional_size(ctx, path) do
      {:ok, _stream, size} when is_integer(size) and size > max_bytes ->
        {:error, :oversized}

      {:ok, stream, size} ->
        case SalixMedia.VideoInput.extract_frames({:stream, stream, size}, video_mime) do
          {:ok, %{frames: frames, sha256: sha256}} when is_list(frames) and frames != [] ->
            blocks = encode_video_frame_blocks(frames)

            if FileBackend.normal_path?(path) do
              cache_key = ScreenshotCache.vfs_video_key(ctx, path, sha256)
              ScreenshotCache.put(cache_key, {:ok, blocks})
            end

            {:ok, blocks}

          {:error, :empty} ->
            {:error, :video_preview_unavailable}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, :too_large} ->
        {:error, :oversized}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp encode_video_frame_blocks(frames) do
    Enum.map(frames, fn frame ->
      %{
        "type" => "image_url",
        "image_url" => %{
          "url" => "data:#{frame.mime};base64," <> Base.encode64(frame.data)
        }
      }
    end)
  end

  defp native_video_mime(block, path) do
    SalixMedia.VideoInput.mime_for(block["mime_type"], path)
  end

  defp encode_image_blocks(preview, preview_mime) do
    [
      %{
        "type" => "image_url",
        "image_url" => %{
          "url" => "data:#{preview_mime};base64," <> Base.encode64(preview)
        }
      }
    ]
  end

  defp prepare_image_bytes(block, path, ctx) do
    with {:ok, _mime} <- native_image_mime(block, path) do
      case read_body(ctx, path, block) do
        {:ok, body} -> prepare_image_bytes_from_body(block, path, body)
        {:error, :too_large} -> {:error, :oversized}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp prepare_image_bytes_from_body(block, path, body) when is_binary(body) do
    with {:ok, mime} <- native_image_mime(block, path) do
      cond do
        byte_size(body) > @max_inline_bytes -> {:error, :oversized}
        animated_gif?(mime, body) -> {:error, :animated_gif}
        true -> SalixMedia.ImageInput.prepare(body, mime)
      end
    end
  end

  defp animated_gif?("image/gif", body), do: gif_frame_count(body) > 1
  defp animated_gif?(_mime, _body), do: false

  defp gif_frame_count(
         <<"GIF", _version::binary-size(3), _width::binary-size(2), _height::binary-size(2),
           packed, _background, _aspect, rest::binary>>
       ) do
    table_bytes = if packed >= 0x80, do: 3 * round(:math.pow(2, rem(packed, 8) + 1)), else: 0

    case rest do
      <<_table::binary-size(^table_bytes), blocks::binary>> -> gif_frame_count(blocks, 0)
      _ -> 0
    end
  end

  defp gif_frame_count(_body), do: 0
  defp gif_frame_count(_blocks, count) when count > 1, do: count
  defp gif_frame_count(<<0x3B, _rest::binary>>, count), do: count

  defp gif_frame_count(
         <<0x2C, _descriptor::binary-size(8), packed, rest::binary>>,
         count
       ) do
    table_bytes = if packed >= 0x80, do: 3 * round(:math.pow(2, rem(packed, 8) + 1)), else: 0

    with <<_table::binary-size(^table_bytes), _lzw_code_size, data::binary>> <- rest,
         {:ok, tail} <- skip_gif_subblocks(data) do
      gif_frame_count(tail, count + 1)
    else
      _ -> count
    end
  end

  defp gif_frame_count(<<0x21, _label, data::binary>>, count) do
    case skip_gif_subblocks(data) do
      {:ok, tail} -> gif_frame_count(tail, count)
      _ -> count
    end
  end

  defp gif_frame_count(_blocks, count), do: count

  defp skip_gif_subblocks(<<0, rest::binary>>), do: {:ok, rest}

  defp skip_gif_subblocks(<<size, _data::binary-size(size), rest::binary>>),
    do: skip_gif_subblocks(rest)

  defp skip_gif_subblocks(_), do: :error

  defp native_image_mime(block, path) do
    declared =
      block["mime_type"]
      |> to_string()
      |> String.split(";", parts: 2)
      |> List.first()
      |> String.downcase()
      |> String.trim()

    inferred = @native_image_extensions[path |> Path.extname() |> String.downcase()]

    cond do
      MapSet.member?(@native_image_mimes, declared) -> {:ok, declared}
      declared in ["", "application/octet-stream"] and is_binary(inferred) -> {:ok, inferred}
      true -> {:error, :unsupported_format}
    end
  end

  defp read_body(ctx, path, %{
         "file_ref" => %{
           "device_id" => device,
           "environment_id" => environment
         }
       })
       when is_binary(device) and device != "" and is_binary(environment) and
              environment not in ["", "vfs"] do
    target = %{device_id: device, environment_id: environment}
    request = %{"action" => "read_image", "args" => %{"path" => path}}

    with {:ok, %{"ok" => true, "image_base64" => encoded}} when is_binary(encoded) <-
           SalixAgent.EnvDispatch.computer_use(ctx_agent_id(ctx), target, request),
         true <- byte_size(encoded) <= 4 * div(@max_inline_bytes + 2, 3),
         {:ok, body} <- Base.decode64(encoded) do
      {:ok, body}
    else
      false -> {:error, :too_large}
      other -> {:error, device_read_failure(other)}
    end
  end

  defp read_body(ctx, path, _block) do
    case FileBackend.read(ctx, path) do
      {:ok, body, false} -> {:ok, body}
      {:ok, _body, true} -> {:error, :too_large}
      {:error, _} = err -> err
    end
  end

  # Why a device screenshot read failed, as the model and a diagnosis need it.
  # The connector answers a missing capture file with this exact text
  # (systems/station/src/connector/computer-use.ts `readImage`); the file is
  # usually gone because the device deletes it 15 minutes after capture.
  defp device_read_failure(
         {:ok, %{"ok" => false, "error" => "screenshot expired or unavailable"}}
       ),
       do: :screenshot_expired

  defp device_read_failure({:ok, %{"ok" => false, "error" => "screenshot exceeds 5 MiB"}}),
    do: :oversized

  # `:no_environment` also covers a device the agent cannot resolve or may not
  # use (`SalixWeb.EnvDispatch.with_vm_operation`); `:disconnected` is a device
  # that dropped during the read (`SalixWeb.ConnectorRecovery`).
  defp device_read_failure({:error, reason}) when reason in [:no_environment, :disconnected],
    do: :device_unreachable

  defp device_read_failure({:error, :timeout}), do: :device_timeout
  defp device_read_failure(_other), do: :device_read_failed

  defp file_path(%{"path" => path}) when is_binary(path), do: path

  defp file_path(%{"file_ref" => %{"environment_id" => "vfs", "path" => path}})
       when is_binary(path),
       do: path

  defp file_path(_block), do: ""

  defp file_name(block, path) do
    [block["file_name"], block["filename"], block["title"], Path.basename(path || "")]
    |> Enum.find_value(fn
      value when is_binary(value) -> if(String.trim(value) == "", do: nil, else: value)
      _ -> nil
    end)
    |> case do
      nil -> "attachment"
      value -> Path.basename(value)
    end
  end

  # A screenshot that expired was usually shown in earlier requests. Say so, or
  # the model reads its own earlier description of it as a mistake.
  defp image_fallback_block(block, path, :screenshot_expired) do
    %{
      "type" => "text",
      "text" =>
        "[Device screenshot #{file_name(block, path)} is no longer on the device " <>
          "(reason=screenshot_expired): the device deletes screenshots 15 minutes after capture. " <>
          "An earlier request may have shown it to you, and what you saw then was true at that time. " <>
          "Do not infer its contents now. Capture again if you need the current screen.]"
    }
  end

  defp image_fallback_block(block, path, reason) do
    reason = normalize_fallback_reason(reason)
    noun = if video_attachment?(block, path), do: "video", else: "image"

    location =
      if is_binary(get_in(block, ["file_ref", "device_id"])) and
           get_in(block, ["file_ref", "environment_id"]) != "vfs",
         do: "device screenshot",
         else: "VFS path"

    %{
      "type" => "text",
      "text" =>
        "[Attached #{noun} could not be included as native image input: " <>
          "#{file_name(block, path)} (#{location}: #{path}); reason=#{reason}. " <>
          if(location == "device screenshot",
            do: "Do not infer image contents. Capture again if you need the screen.]",
            else: inspect_guidance()
          )
    }
  end

  # Not an error path. Every inbound attachment arrives as this note, and so
  # does an image the template's model cannot accept. Both say the same thing
  # to the model, because the same tool answers both.
  defp workspace_note_block(block, path) do
    noun =
      cond do
        image_attachment?(block, path) -> "image"
        video_attachment?(block, path) -> "video"
        true -> "file"
      end

    %{
      "type" => "text",
      "text" =>
        "[Attached #{noun} is available in the agent workspace, not in this request: " <>
          "#{file_name(block, path)} (VFS path: #{path}). " <> inspect_guidance()
    }
  end

  # Names the attachment, nothing more. Unlike `native_image_mime/2` this
  # accepts the formats no provider takes and nothing here converts — an SVG is
  # still an image to the person who sent it.
  defp image_attachment?(block, path) do
    declared = block["mime_type"] |> to_string() |> String.downcase() |> String.trim()

    String.starts_with?(declared, "image/") or
      match?({:ok, _mime}, native_image_mime(Map.delete(block, "mime_type"), path))
  end

  defp video_attachment?(block, path) do
    declared = block["mime_type"] |> to_string() |> String.downcase() |> String.trim()
    String.starts_with?(declared, "video/") or SalixMedia.VideoInput.video_path?(path)
  end

  defp inspect_guidance do
    "Read it yourself before describing it: fs.read_file for text, images, or videos " <>
      "(sampled keyframes), audio.transcribe for audio or video speech, or stage " <>
      "it on a connected runner with env.copy and convert it with env.exec. That read is " <>
      "refused when the file is an image or video, this model takes no image input, and no vision " <>
      "describer is configured. Report the failure explicitly if you cannot read it; never " <>
      "guess at its contents.]"
  end

  defp ctx_agent_id(ctx) when is_map(ctx), do: ctx[:agent_id] || ctx["agent_id"]
  defp ctx_agent_id(_ctx), do: nil
end
