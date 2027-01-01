defmodule SalixIM.ConversationAttachments do
  @moduledoc """
  Owner-bound file references and receiving Agent workspace projections.

  Delivery preparation and its bounded retry outcome are modeled in
  tla/salix/AttachmentMaterialization.tla; ParticipantActor remains the owner.
  """

  require Logger

  alias SalixIM.Conversations
  alias SalixIM.Ports.AgentWorkspace
  alias SalixMedia.{VideoCompat, VideoInput}

  @max_download_bytes 10_000_000
  @max_file_name_bytes 1_024
  @max_user_uploads 64
  @message_video_compat_budget_ms 90_000
  @normalized_video_prefix "/.conversation-attachments/normalized/"
  @user_upload ~r/\(workspace file: (\/uploads\/[A-Za-z0-9_-]{22}-([A-Za-z0-9._-]{1,255}))\)/
  @upload_path ~r|\A/uploads/[A-Za-z0-9_-]{22}-[A-Za-z0-9._-]{1,255}\z|

  @doc """
  Binds a user's composer uploads before the Conversation owner accepts a Task Message.

  The Group's Router VFS authorizes each path. The Message retains the blob
  references, so later path changes cannot change an accepted attachment.
  `ConversationMessage.build/3` never takes `owner_uploads` from caller input.
  """
  def bind_user_uploads(group_id, %{"actor_type" => "user", "content" => content} = message)
      when is_list(content) do
    uploads =
      for(
        %{"type" => "text", "text" => text} <- content,
        is_binary(text),
        [path, name] <- Regex.scan(@user_upload, text, capture: :all_but_first),
        do: {path, name}
      )
      |> Enum.uniq()

    case uploads do
      [] ->
        {:ok, message}

      uploads when length(uploads) > @max_user_uploads ->
        {:error, {:task_upload_over_limit, @max_user_uploads}}

      uploads ->
        with {:ok, group} <- SalixIM.GroupDirectory.get_group(group_id),
             router when is_binary(router) and router != "" <- group["router_agent_id"],
             {:ok, files} <-
               map(uploads, fn upload, _index -> bind_user_upload(router, upload) end) do
          {:ok, Map.put(message, "owner_uploads", %{"agent_id" => router, "files" => files})}
        else
          {:error, _} = error -> error
          _ -> {:error, {:bad_request, "Group upload storage is unavailable."}}
        end
    end
  end

  def bind_user_uploads(_group_id, message), do: {:ok, message}

  defp bind_user_upload(router, {path, name}) do
    case AgentWorkspace.file_ref(router, path) do
      {:ok, ref} ->
        {:ok, %{"type" => "file", "path" => path, "file_name" => name, "blob_ref" => ref}}

      {:error, _reason} ->
        {:error, {:task_upload_unavailable, name}}
    end
  end

  @doc """
  Binds an uploaded meeting recording referenced by a server-authored
  `desktop_meeting` finalize message against the Group Router VFS.

  Called exclusively by `SalixIM.ConversationActor` during `desktop_meeting`
  finalization (never on raw user message sends). Verifies that the upload path
  exists in the group's Router VFS and matches the declared byte size, returning
  an owner-bound `owner_uploads` payload whose immutable `blob_ref` is later
  projected zero-copy into the Task Worker's VFS on delivery.
  """
  def bind_meeting_upload(
        group_id,
        %{
          "actor_type" => "user",
          "content" => content,
          "metadata" => %{"message_type" => "meeting_recording"}
        }
      )
      when is_binary(group_id) and is_list(content) do
    file_blocks = Enum.filter(content, &match?(%{"type" => "file"}, &1))

    case file_blocks do
      [] ->
        {:ok, nil}

      [block] ->
        with path when is_binary(path) <- block["path"],
             true <- Regex.match?(@upload_path, path),
             expected_size when is_integer(expected_size) and expected_size > 0 <- block["size"],
             {:ok, group} <- SalixIM.GroupDirectory.get_group(group_id),
             router when is_binary(router) and router != "" <- group["router_agent_id"] do
          name = file_name(block)

          case AgentWorkspace.file_ref(router, path) do
            {:ok, %{"size" => actual_size} = ref} when actual_size == expected_size ->
              file =
                %{
                  "type" => "file",
                  "path" => path,
                  "file_name" => name,
                  "size" => actual_size,
                  "blob_ref" => ref
                }
                |> maybe_put_mime_type(block["mime_type"])

              {:ok, %{"agent_id" => router, "files" => [file]}}

            {:ok, %{"size" => _other}} ->
              {:error, {:bad_request, "Uploaded recording size mismatch"}}

            {:error, _reason} ->
              {:error, {:task_upload_unavailable, name}}
          end
        else
          {:error, _} = error -> error
          false -> {:error, {:bad_request, "Invalid desktop meeting upload path"}}
          _ -> {:error, {:bad_request, "Invalid desktop meeting upload"}}
        end

      _multiple ->
        {:error, {:bad_request, "Meeting recording may attach at most one uploaded file"}}
    end
  end

  def bind_meeting_upload(_group_id, _message), do: {:ok, nil}

  defp maybe_put_mime_type(file, mime) when is_binary(mime) and mime != "",
    do: Map.put(file, "mime_type", mime)

  defp maybe_put_mime_type(file, _mime), do: file

  @doc """
  Reads one immutable attachment from an already authorized group's Message.

  Only Agent messages carry the agent-send binding authority. Other senders
  may persist arbitrary content metadata, including blob_ref and agent_id.
  The exact canonical Message is the capability; an Agent workspace path or
  a caller-supplied ref is never a download target. Bytes are consumed here
  before crossing a product RPC boundary. No storage or lifecycle is mutated.
  """
  def fetch(group_id, conversation_id, message_id, index)
      when is_binary(group_id) and is_binary(conversation_id) and is_binary(message_id) and
             is_integer(index) and index >= 0 do
    with {:ok, message} <-
           Conversations.get_group_conversation_message(group_id, conversation_id, message_id),
         %{"actor_type" => "agent", "agent_id" => agent_id, "content" => content}
         when is_binary(agent_id) and agent_id != "" and is_list(content) <- message,
         %{"type" => type, "blob_ref" => %{"size" => size} = ref} = block
         when type in ["file", "image", "dynamic_ui"] and is_integer(size) and size >= 0 <-
           Enum.at(content, index),
         :ok <- download_size(size),
         {:ok, filename} <- download_filename(block),
         {:ok, stream, actual_size, _filename} <-
           AgentWorkspace.read_ref_stream(agent_id, ref, filename),
         :ok <- download_size(actual_size),
         {:ok, body} <- read_download_stream(stream) do
      {:ok, %{filename: filename, body: body}}
    else
      {:error, _reason} = error -> error
      _ -> {:error, :not_found}
    end
  end

  def fetch(_group_id, _conversation_id, _message_id, _index), do: {:error, :not_found}

  defp download_size(size) when is_integer(size) and size >= 0 and size <= @max_download_bytes,
    do: :ok

  defp download_size(size) when is_integer(size) and size > @max_download_bytes,
    do: {:error, :too_large}

  defp download_size(_), do: {:error, :not_found}

  defp download_filename(block) do
    filename = file_name(block)

    if filename not in ["", ".", "..", "/"] and byte_size(filename) <= @max_file_name_bytes,
      do: {:ok, filename},
      else: {:error, :not_found}
  end

  defp read_download_stream(stream) do
    stream
    |> Enum.reduce_while({[], 0}, fn
      chunk, {chunks, total} when is_binary(chunk) ->
        case download_size(total + byte_size(chunk)) do
          :ok -> {:cont, {[chunk | chunks], total + byte_size(chunk)}}
          error -> {:halt, error}
        end

      _chunk, _acc ->
        {:halt, {:error, :attachment_unavailable}}
    end)
    |> case do
      {:error, _reason} = error -> error
      {chunks, _size} -> {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}
    end
  rescue
    _error -> {:error, :attachment_unavailable}
  catch
    _kind, _reason -> {:error, :attachment_unavailable}
  end

  def bind_sender_files(agent_id, content) when is_list(content),
    do: map(content, fn block, _index -> bind(agent_id, block) end)

  def bind_sender_files(_agent_id, content), do: {:ok, content}

  @doc """
  Deterministically normalizes incompatible video attachments (e.g. VP9-in-MP4, AV1, WebM/MKV)
  to universally playable H.264/AAC MP4 blobs before persisting an Agent message.

  Runs outside `ConversationActor` in the caller process and always fails open: already
  compatible H.264/HEVC MP4s, oversized videos (> 50 MiB), non-video attachments, or any
  `ffmpeg`/`ffprobe` error leave the original block and `blob_ref` untouched.
  """
  def normalize_video_attachments(agent_id, content, opts \\ [])

  def normalize_video_attachments(agent_id, content, opts)
      when is_binary(agent_id) and agent_id != "" and is_list(content) and is_list(opts) do
    shared_opts =
      Keyword.put_new_lazy(opts, :deadline_ms, fn ->
        SystemsClock.monotonic_time(:millisecond) + @message_video_compat_budget_ms
      end)

    normalized = Enum.map(content, &normalize_video_block(agent_id, &1, shared_opts))
    {:ok, normalized}
  end

  def normalize_video_attachments(_agent_id, content, _opts), do: {:ok, content}

  defp normalize_video_block(
         agent_id,
         %{"type" => "file", "blob_ref" => %{"size" => size} = ref} = block,
         opts
       )
       when is_integer(size) and size > 0 do
    max_source_bytes = Keyword.get(opts, :max_source_bytes, VideoCompat.max_source_bytes())
    name = file_name(block)

    with true <- size <= max_source_bytes,
         {:ok, mime} <- VideoInput.mime_for(block["mime_type"], name) do
      normalized_path = normalized_video_path(ref)
      file_ref = Keyword.get(opts, :file_ref, &AgentWorkspace.file_ref/2)

      case file_ref.(agent_id, normalized_path) do
        {:ok, %{"uuid" => _, "hash" => _, "size" => cached_size} = cached_ref}
        when is_integer(cached_size) and cached_size > 0 ->
          apply_normalized_video_block(block, name, normalize_blob_ref(cached_ref))

        _miss ->
          transcode_and_store_video_block(
            agent_id,
            block,
            ref,
            name,
            mime,
            normalized_path,
            max_source_bytes,
            opts
          )
      end
    else
      _ -> block
    end
  rescue
    error ->
      Logger.warning(
        "video attachment compatibility check failed unexpectedly (fail-open): #{Exception.message(error)}"
      )

      block
  end

  defp normalize_video_block(_agent_id, block, _opts), do: block

  defp transcode_and_store_video_block(
         agent_id,
         block,
         ref,
         name,
         mime,
         normalized_path,
         max_source_bytes,
         opts
       ) do
    read_stream = Keyword.get(opts, :read_ref_stream, &AgentWorkspace.read_ref_stream/3)
    write_stream = Keyword.get(opts, :write_stream, &AgentWorkspace.write_stream/3)
    ensure_playable = Keyword.get(opts, :ensure_playable, &VideoCompat.ensure_playable/4)

    with {:ok, stream, actual_size, _filename} <- read_stream.(agent_id, ref, name),
         true <- is_integer(actual_size) and actual_size > 0 and actual_size <= max_source_bytes do
      store_fun = fn %{path: out_path} ->
        case write_stream.(agent_id, normalized_path, File.stream!(out_path, 65_536)) do
          {:ok, stored_ref} -> {:ok, normalize_blob_ref(stored_ref)}
          {:error, reason} -> {:error, reason}
        end
      end

      compat_opts =
        Keyword.take(opts, [
          :ffmpeg,
          :ffprobe,
          :max_source_bytes,
          :max_output_bytes,
          :probe_timeout_ms,
          :transcode_timeout_ms,
          :deadline_ms
        ])

      case ensure_playable.({:stream, stream, actual_size}, mime, store_fun, compat_opts) do
        {:ok, {:transcoded, %{"uuid" => _, "hash" => _, "size" => new_size} = new_ref}}
        when is_integer(new_size) and new_size > 0 ->
          apply_normalized_video_block(block, name, new_ref)

        {:ok, :unchanged} ->
          block

        {:error, reason} ->
          Logger.warning(
            "video attachment compatibility check skipped (fail-open): agent=#{agent_id} name=#{name} reason=#{inspect(reason)}"
          )

          block
      end
    else
      _ -> block
    end
  end

  defp apply_normalized_video_block(block, name, %{"size" => new_size} = new_ref) do
    updated_name = mp4_file_name(name)

    block
    |> Map.put("blob_ref", new_ref)
    |> Map.put("mime_type", "video/mp4")
    |> Map.put("file_name", updated_name)
    |> then(fn updated ->
      if is_binary(updated["title"]) and updated["title"] != "" do
        Map.put(updated, "title", mp4_file_name(updated["title"]))
      else
        updated
      end
    end)
    |> then(fn updated ->
      if Map.has_key?(updated, "size"),
        do: Map.put(updated, "size", new_size),
        else: updated
    end)
  end

  defp normalized_video_path(%{} = ref) do
    raw =
      cond do
        is_binary(ref["hash"]) and Regex.match?(~r/\A[0-9a-fA-F]{16,128}\z/, ref["hash"]) ->
          String.downcase(ref["hash"])

        is_binary(ref["uuid"]) and Regex.match?(~r/\A[A-Za-z0-9_-]{8,128}\z/, ref["uuid"]) ->
          ref["uuid"]

        true ->
          :crypto.hash(:sha256, :erlang.term_to_binary(ref))
          |> Base.encode16(case: :lower)
      end

    @normalized_video_prefix <> raw <> ".mp4"
  end

  defp normalize_blob_ref(%{kind: kind, uuid: uuid, size: size, hash: hash}) do
    %{"kind" => kind, "uuid" => uuid, "size" => size, "hash" => hash}
  end

  defp normalize_blob_ref(%{"kind" => kind, "uuid" => uuid, "size" => size, "hash" => hash}) do
    %{"kind" => kind, "uuid" => uuid, "size" => size, "hash" => hash}
  end

  defp mp4_file_name(name) when is_binary(name) do
    ext = name |> Path.extname() |> String.downcase()

    if ext in [".mp4", ".m4v"] do
      name
    else
      stem = String.slice(name, 0, max(String.length(name) - String.length(ext), 0))
      if stem == "", do: "video.mp4", else: stem <> ".mp4"
    end
  end

  def materialize_messages(agent_id, messages) when is_list(messages),
    do: map(messages, fn message, _index -> materialize_message(agent_id, message, :read) end)

  def materialize_delivery(agent_id, %{
        "source_actor_type" => "agent",
        "source_agent_id" => source_agent_id,
        "message_id" => message_id,
        "message_content" => content
      }) do
    message = %{
      "actor_type" => "agent",
      "agent_id" => source_agent_id,
      "message_id" => message_id,
      "content" => content
    }

    with {:ok, message} <- materialize_message(agent_id, message, :delivery),
         do: {:ok, message["content"]}
  end

  def materialize_delivery(_agent_id, %{"message_content" => content}), do: {:ok, content}

  @doc """
  Projects owner-bound user uploads zero-copy into the receiving Agent's VFS on
  delivery: `"file"` blocks (such as uploaded meeting recordings) and the
  uploads that `"text"` blocks name (`(workspace file: /uploads/…)`).

  Only paths that match an owner-bound entry in `owner_uploads` (authorized at
  message acceptance from the Group Router VFS) are projected.
  Caller-supplied `"blob_ref"` metadata is always stripped and never trusted.
  """
  def materialize_user_uploads(
        agent_id,
        %{
          "source_actor_type" => "user",
          "message_id" => message_id,
          "message_content" => content,
          "owner_uploads" => %{"agent_id" => source_agent_id, "files" => owner_files}
        }
      )
      when is_binary(agent_id) and agent_id != "" and is_binary(message_id) and
             is_list(content) and is_binary(source_agent_id) and is_list(owner_files) and
             owner_files != [] do
    bound_by_path =
      for %{"path" => p, "blob_ref" => %{} = _ref} = file <- owner_files,
          is_binary(p) and p != "",
          into: %{},
          do: {p, file}

    if map_size(bound_by_path) == 0 do
      {:ok, content, []}
    else
      content
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, [], []}, fn {block, index}, {:ok, acc, refs} ->
        case materialize_user_upload_block(
               agent_id,
               source_agent_id,
               message_id,
               index,
               block,
               bound_by_path
             ) do
          {:ok, mapped, nil} -> {:cont, {:ok, [mapped | acc], refs}}
          {:ok, mapped, ref_block} -> {:cont, {:ok, [mapped | acc], [ref_block | refs]}}
          {:error, _} = error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, mapped, refs} -> {:ok, Enum.reverse(mapped), Enum.reverse(refs)}
        error -> error
      end
    end
  end

  def materialize_user_uploads(_agent_id, %{"message_content" => content}),
    do: {:ok, content, []}

  defp materialize_user_upload_block(
         agent_id,
         source_agent_id,
         message_id,
         index,
         %{"type" => "file", "path" => source_path} = block,
         bound_by_path
       )
       when is_binary(source_path) do
    case Map.fetch(bound_by_path, source_path) do
      {:ok, %{"blob_ref" => %{} = ref} = bound} ->
        resolved_name = file_name(Map.put_new(block, "file_name", bound["file_name"]))

        if source_agent_id == agent_id do
          mapped =
            block
            |> Map.put("file_name", resolved_name)
            |> Map.delete("blob_ref")

          {:ok, mapped, mapped}
        else
          target = target_path(message_id, index, Map.put(block, "file_name", resolved_name))

          case AgentWorkspace.put_ref(agent_id, target, ref, preserve_error: true) do
            {:ok, _file} ->
              mapped =
                block
                |> Map.put("path", target)
                |> Map.put("file_name", resolved_name)
                |> Map.delete("blob_ref")

              {:ok, mapped, mapped}

            {:error, reason} ->
              {:error, {:conversation_attachment, source_path, reason}}
          end
        end

      :error ->
        {:ok, block, nil}
    end
  end

  # The composer names each upload in the words. The upload goes to the path the
  # words say, where a Task's first Message already has it (`ModelMentionTask`).
  # Upload paths are unique: a file already there is this upload, which the
  # receiving Agent may have changed since.
  defp materialize_user_upload_block(
         agent_id,
         source_agent_id,
         _message_id,
         _index,
         %{"type" => "text", "text" => text} = block,
         bound_by_path
       )
       when is_binary(text) and agent_id != source_agent_id do
    @user_upload
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.reduce_while({:ok, block, nil}, fn [path, _name], ok ->
      with %{"blob_ref" => ref} <- bound_by_path[path],
           {:error, _absent} <- AgentWorkspace.file_ref(agent_id, path),
           {:error, reason} <- AgentWorkspace.put_ref(agent_id, path, ref, preserve_error: true) do
        {:halt, {:error, {:conversation_attachment, path, reason}}}
      else
        _unbound_or_shared -> {:cont, ok}
      end
    end)
  end

  defp materialize_user_upload_block(
         _agent_id,
         _source_agent_id,
         _message_id,
         _index,
         block,
         _bound_by_path
       ),
       do: {:ok, block, nil}

  defp bind(_agent_id, block) when not is_map(block), do: {:ok, block}

  # ui_ref projects the original blob identity. A mutable VFS path must not
  # silently substitute another version between creation and explicit send.
  # The owning workspace still authorizes the read; the reference grants nothing.
  defp bind(agent_id, %{"type" => "dynamic_ui"} = block) do
    with {:ok, %{"uuid" => uuid} = ref} <- AgentWorkspace.file_ref(agent_id, path(block)),
         true <- uuid == block["ui_ref"] do
      {:ok, Map.put(block, "blob_ref", ref)}
    else
      false -> {:error, "UI content changed. Create a new UI version before sending it."}
      {:error, reason} -> error(path(block), reason)
      _ -> {:error, "UI content requires its original file in the sender workspace."}
    end
  end

  defp bind(agent_id, %{"type" => "file"} = block) do
    case path(block) do
      "" ->
        {:error,
         "File attachments require a non-empty top-level path in the Agent VFS. " <>
           ~s(Use {"type":"file","path":"/artifacts/report.pdf","file_name":"report.pdf"}. ) <>
           "Copy files from a host or remote environment into your own Agent VFS first. " <>
           "file_ref and a supplied blob_ref cannot replace path."}

      _path ->
        bind_path(agent_id, block)
    end
  end

  defp bind(agent_id, block), do: bind_path(agent_id, block)

  defp bind_path(agent_id, block) do
    case path(block) do
      "" ->
        {:ok, Map.delete(block, "blob_ref")}

      path ->
        case AgentWorkspace.file_ref(agent_id, path) do
          {:ok, ref} ->
            {:ok, block |> Map.put("file_name", file_name(block)) |> Map.put("blob_ref", ref)}

          {:error, reason} ->
            error(path, reason)
        end
    end
  end

  defp materialize_message(
         agent_id,
         %{
           "actor_type" => "agent",
           "agent_id" => source_agent_id,
           "message_id" => message_id,
           "content" => content
         } = message,
         mode
       )
       when is_list(content) do
    with {:ok, content} <-
           map(content, fn block, index ->
             materialize(agent_id, source_agent_id, message_id, index, block, mode)
           end),
         do: {:ok, Map.put(message, "content", content)}
  end

  defp materialize_message(
         agent_id,
         %{
           "actor_type" => "user",
           "message_id" => message_id,
           "content" => content,
           "owner_uploads" =>
             %{"agent_id" => _source_agent_id, "files" => owner_files} = owner_uploads
         } = message,
         mode
       )
       when is_list(content) and is_list(owner_files) and owner_files != [] do
    delivery = %{
      "source_actor_type" => "user",
      "message_id" => message_id,
      "message_content" => content,
      "owner_uploads" => owner_uploads
    }

    case materialize_user_uploads(agent_id, delivery) do
      {:ok, mapped, _refs} ->
        {:ok, Map.put(message, "content", mapped)}

      {:error, {:conversation_attachment, source_path, reason}} when mode != :delivery ->
        error(source_path, reason)

      {:error, _} = error ->
        error
    end
  end

  defp materialize_message(_agent_id, message, _mode), do: {:ok, message}

  defp materialize(agent_id, source_agent_id, message_id, index, block, mode) do
    source_path = path(block)
    # Resolve against the sender's path before a recipient path adds its prefix.
    block = if source_path != "", do: Map.put(block, "file_name", file_name(block)), else: block

    cond do
      source_path == "" or source_agent_id == agent_id ->
        {:ok, Map.delete(block, "blob_ref")}

      true ->
        immutable_ref? = is_map(block["blob_ref"])

        with {:ok, ref} <- ref(source_agent_id, source_path, block["blob_ref"]),
             target_path = target_path(message_id, index, block),
             {:ok, _file} <-
               AgentWorkspace.put_ref(agent_id, target_path, ref, preserve_error: true) do
          {:ok, block |> put_path(target_path) |> Map.delete("blob_ref")}
        else
          {:error, _reason} when not immutable_ref? ->
            {:ok, Map.delete(block, "blob_ref")}

          {:error, reason} when mode == :delivery ->
            {:error, {:conversation_attachment, source_path, reason}}

          {:error, reason} ->
            error(source_path, reason)
        end
    end
  end

  defp ref(_agent_id, _path, %{} = ref), do: {:ok, ref}
  defp ref(agent_id, path, _ref), do: AgentWorkspace.file_ref(agent_id, path)

  defp path(%{"type" => type, "path" => path})
       when type in ["file", "dynamic_ui"] and is_binary(path),
       do: String.trim(path)

  defp path(%{
         "type" => "image",
         "file_ref" => %{"environment_id" => "vfs", "path" => path}
       })
       when is_binary(path),
       do: String.trim(path)

  defp path(%{"type" => "image", "path" => path}) when is_binary(path),
    do: String.trim(path)

  defp path(_block), do: ""

  defp put_path(%{"type" => "image"} = block, path),
    do:
      block
      |> Map.put("file_ref", %{"environment_id" => "vfs", "path" => path})
      |> Map.delete("path")

  defp put_path(block, path), do: Map.put(block, "path", path)

  @doc """
  The attachment filename shared by Salix delivery and product downloads.

  The producer's `file_name` is authoritative. `title` is display-only.
  Keep extensionless names and explicit names different from the source basename.
  Files use top-level `path`. Images use VFS `file_ref.path`, then top-level `path`.
  Non-VFS refs supply no filename evidence. Existing basename normalization applies.

  Older producers appended a description to `file_name`. Preserve a name equal
  to the complete source basename. Recover that basename only when a spaced
  description separator and nonempty text follow it. An intentional rename of
  that same form is indistinguishable and follows this convention.
  Other explicit names stay unchanged. Dots and extensions do not determine validity.
  Without a usable source, keep the explicit name. Without either, use `attachment`.

  Sender binding and recipient copies retain this name before paths change.
  Downloads apply the same rule to old Messages without rewriting stored content.
  Byte limits and authorization still apply separately.
  """
  def file_name(block) do
    explicit = basename(block["file_name"])
    source = basename(path(block))

    cond do
      is_nil(explicit) -> source || "attachment"
      is_nil(source) or explicit == source -> explicit
      legacy_description?(explicit, source) -> source
      true -> explicit
    end
  end

  # The legacy convention compares the complete source name.
  # Dots, extensions and separators inside that source name carry no meaning.
  defp legacy_description?(explicit, source) do
    Enum.any?([" - ", " – ", " — "], fn separator ->
      prefix = source <> separator

      String.starts_with?(explicit, prefix) and
        String.trim(String.replace_prefix(explicit, prefix, "")) != ""
    end)
  end

  defp basename(value) when is_binary(value) do
    case value |> String.trim() |> Path.basename() do
      name when name in ["", ".", "..", "/"] -> nil
      name -> name
    end
  end

  defp basename(_value), do: nil

  defp target_path(message_id, index, block) do
    filename =
      block
      |> file_name()
      |> String.replace(~r/[^\p{L}\p{N}._ -]+/u, "_")
      |> truncate_preserving_ext(120)

    filename = if filename == "", do: "attachment", else: filename
    "/.conversation-attachments/#{message_id}/#{index}-#{filename}"
  end

  defp truncate_preserving_ext(name, max_chars) do
    if String.length(name) <= max_chars do
      name
    else
      ext = Path.extname(name)

      if ext != "" and String.length(ext) <= 16 and String.length(ext) < max_chars do
        stem = String.slice(name, 0, max_chars - String.length(ext))
        stem <> ext
      else
        String.slice(name, 0, max_chars)
      end
    end
  end

  @doc false
  def error_message(path, reason),
    do: "cannot share Conversation attachment #{path}: #{inspect(reason)}"

  defp error(path, reason), do: {:error, error_message(path, reason)}

  defp map(items, fun) do
    items
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {item, index}, {:ok, acc} ->
      case fun.(item, index) do
        {:ok, mapped} -> {:cont, {:ok, [mapped | acc]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, mapped} -> {:ok, Enum.reverse(mapped)}
      error -> error
    end
  end
end
