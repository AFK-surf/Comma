defmodule SalixAgent.Tools.Peers do
  @moduledoc """
  Remote environment tools. Agent management lives in Tools.AgentManagement.
  Funs follow the SalixAgent.Tools contract: (args, ctx), returning content or
  a tool failure. Context carries the owning Agent and Session identities.

  A target whose device_id is `station:<id>` is a Comma station and
  routes through `SalixAgent.Stations.Env` (exec, process and copy only).
  Other environment tools route through the `SalixAgent.EnvDispatch` seam
  (configured via `SystemsRuntime.get_env(:salix_agent, :env_dispatch, ...)`,
  default `SalixAgent.EnvDispatch.None`). When the seam reports
  `{:error, :no_environment}`, tools raise willow's ToolUnavailable-shaped
  message: `tool "<name>" unavailable (not_installed): no environment
  connected`, unless a read of the target device then shows that the device
  is unknown or has no environment of that id (the message says which).

  ## Simplifications vs willow (per HARD-RULE doc requirement)

    * `device.list` — bounded device summaries with an opaque next_cursor.
      `device.get` reads one device including its environments and runtimes.
      VFS remains the agent-owned file target of env.copy; it is not a device.
    * `env.exec` — the tool function performs one environment RPC; runtime-level
      async conversion parks it immediately when no completion message is already
      available, without waiting in the session actor mailbox.
      `description` validation (required, ≤ 39 chars) matches the original behavior.
      `credential_env` IS ported (willow `internal/oauth/resolver.go`
      `Resolveenv.execCredentials`): entries resolve through
      `SalixAgent.OAuthCredentials` into the `"env"` map forwarded to
      `EnvDispatch.exec`, resolved values win over any caller-supplied env,
      and the `credential_env` references are STRIPPED — the connector never
      sees them. Resolution errors raise willow's per-entry format
      (`oauth credential {provider}/{alias} for {env_var}: {reason}`).
      Persistent processes and host-access permission gating are not ported.
    * `env.copy` — willow's inter-environment copy surface. VFS→VFS keeps the
      manifest-ref copy fast path; any remote side goes through
      `EnvDispatch.read_stream` / `write_stream`. This is a streaming tool, so
      it is not governed by the 10MB full-read/full-write cap used by
      `fs.read_file`/`fs.write_file`. Comma extends it with optional
      `src_agent_id` / `dst_agent_id` group-local peer qualifiers
      (vfs-only): peer VFS→VFS always streams into a fresh isolated destination
      blob (`AgentWorkspace.prepare_isolated_copy_entry/4`, no cross-agent blob
      ref sharing), and a peer destination is committed through
      `AgentActor.commit_workspace_operation/5` under a deterministic operation
      id; peer↔remote sides stream chunked via `AgentWorkspace.stream` /
      `SalixStore.Blob.put_stream`. Group membership is the security boundary,
      so the tool stays available to all roles.
    * `env.computer_use` — `action=help` returns willow's mode overview verbatim
      and never touches the seam. Other actions forward
      `{environment, action, thinking?, args?}` and map the connector
      envelope exactly like willow's `computerUseResultFromRaw` (error →
      raise; `result` → `{"result": ...}`; else message/mode/help/text
      joined). Images return temporary device references for model input.
      The start/permission authorization flows (capability requests, waits)
      and the process-wide serialization gate are not ported.
  """

  require SystemsRuntime.Proc

  alias SalixAgent.{
    AgentActor,
    AgentControl,
    AgentWorkspace,
    EnvDispatch,
    FileBackend,
    OAuthStore,
    VoiceDevicePolicy
  }

  alias SalixStore.{Blob, Ids}

  @normal_auto_wait_seconds SalixAgent.Tools.AsyncPolicy.normal_tool_auto_wait_seconds()
  @worker_role_opts [roles: ["worker"], safety: "write"]
  @vm_lifecycle_error_classes [
    :vm_waking,
    :vm_archiving,
    :vm_rolling_update,
    :vm_service_upgrading
  ]

  @doc "Tool defs in willow registry order (`internal/tools/registry.go`)."
  @spec defs() :: [
          {String.t(), String.t(), (map(), map() -> term()), pos_integer()}
          | {String.t(), String.t(), (map(), map() -> term()), pos_integer(), keyword()}
        ]
  def defs do
    [
      {"env.exec",
       "Execute a shell command on a remote environment. Always provide a short description under 20 characters explaining what the command is for. Requires device_id and environment (the stable environment_id from device.get). Commands without an already-available completion continue as background tool calls and report completion through session notifications. " <>
         "On a connected Comma desktop device, drive the Comma in-app browser via `comma run` / `comma call in-app-browser` through this tool rather than `env.computer_use`. " <>
         "Use credential_env to inject group-scoped OAuth credentials (e.g. GitHub, Linear, Notion) into specific environment variables for this single subprocess. " <>
         "The command runs in a POSIX shell (sh) on every OS, Git Bash on Windows; on a Windows device set shell to powershell for a PowerShell command. " <>
         "On macOS, an authorized action can request native OS authorization with osascript's `do shell script ... with administrator privileges`. " <>
         "A permission error does not automatically request elevation. Set a bounded timeout that allows user interaction. " <>
         "Do not resubmit a running command. On cancellation, do not retry without renewed user authorization. " <>
         "completed means the process exited. Check exit_code and verify the requested outcome before reporting success.",
       &__MODULE__.exec/2, @normal_auto_wait_seconds},
      {"env.process_list", "List long-lived processes running in a station environment.",
       &__MODULE__.process_list/2, @normal_auto_wait_seconds},
      {"env.process_write",
       "Write text to stdin of a long-lived process in a station environment.",
       &__MODULE__.process_write/2, @normal_auto_wait_seconds},
      {"env.process_tail",
       "Read recent output from a long-lived process in a station environment, optionally waiting for new output.",
       &__MODULE__.process_tail/2, @normal_auto_wait_seconds},
      {"env.copy",
       "Copy a file between any two environments (VFS or remote).\n\nUse src_environment and dst_environment, with src_device_id/dst_device_id for each remote side; pass vfs for agent-owned files. Set src_agent_id or dst_agent_id (vfs only) to copy from or to a group-local peer agent's vfs; use known Agent ids supplied by the Router or Task context.",
       &__MODULE__.copy/2, @normal_auto_wait_seconds},
      {"device.list",
       "Discover one bounded page of devices in the current workspace. A page can be short or empty while next_cursor is set: pass it to read the rest before concluding a device is absent. A connected device says in tasks_readiness whether it takes Tasks: ready, device_needs_access (its user must set Access to Full in Comma Settings > Devices), device_needs_station (it runs no station) or station_outdated (its station is too old). station_id is the station the device last proved it runs. Use device.get with a device_id for its environments, permissions and runtime details. Known device and environment ids can be used directly without discovery.",
       &__MODULE__.list_devices/2, @normal_auto_wait_seconds,
       [workspace_capability: :local_computers]},
      {"device.get",
       "Read one known device by device_id, including its current command environments, permissions, capabilities, station health and runtime availability. tasks_readiness says whether a connected device takes Tasks: ready, device_needs_access (its user must set Access to Full in Comma Settings > Devices), device_needs_station (it runs no station) or station_outdated (its station is too old). station_id is the station the device last proved it runs. Only after a successful lookup, for a permission_required environment, explain permission_message and ask the user to enable access before retrying. On a lookup error, follow its recovery guidance instead of treating previous device state as current. This query does not probe, reconnect, wake, rebind or repair.",
       &__MODULE__.get_device/2, @normal_auto_wait_seconds,
       [workspace_capability: :local_computers]},
      {"env.computer_use",
       "Desktop automation for native desktop apps on a connected personal computer (unavailable on workspace stations). Never use it to open URLs, interact with websites, drive a web browser, or drive Comma itself: for websites and web tasks use direct APIs, the cloud browser (`browser.*`), or Comma's in-app browser via `env.exec` (`comma run` / `comma call in-app-browser`), and if a website requires sign-in or confirmation, ask the user in that browser instead of falling back to `env.computer_use`. Use a known environment with computer_use_tool capability directly; with a known device_id, omit environment to use its one computer_use_tool environment; use device.list when the device is unknown. action=help is optional guidance for the available modes, not a prerequisite.",
       &__MODULE__.computer_use/2, @normal_auto_wait_seconds},
      {"device.screens",
       "List the screens of the user's computer that can be opened live in this conversation: its display, its booted iOS Simulators and its Android emulators and phones, each with its comma:screen link. When a person asks to see an app, a simulator or a screen, that link is the answer, not a screenshot. A message line that is only that link, with a blank line before and after it, shows the screen as a live card in Comma, which the computer's user opens and drives. Also lists simulators and Android Virtual Devices that could start. Requires device_id and environment from device.get.",
       &__MODULE__.screens/2, @normal_auto_wait_seconds,
       [workspace_capability: :local_computers]},
      {"device.find_files",
       "Search local file metadata on a user's computer without reading file contents (available in read and full device access modes; not supported on station:<id>; macOS home directory only; when Spotlight is off, an empty list does not mean no file exists). Use this first to locate local files by filename, kind, or recency. During an authenticated desktop voice call, if you have im_api.voice.present_file (Router), pass a single reliable match's device_id and path to it directly (no upload); if you are a Worker without voice tools, return the device_id and path to the Router to present it. In non-voice conversations, or when present_file returns different_device, copy the file to VFS with env.copy before sending it. When multiple matches share a name or truncated is true, confirm with the user first. With a known device_id, omit environment to use the computer's only non-VFS environment. Use device.list only for an unknown device. If several environments match, specify one and use device.get only if you need details.",
       &__MODULE__.find_files/2, @normal_auto_wait_seconds,
       [workspace_capability: :local_computers]},
      {"env.android",
       "Lease and operate one authorized Android device: a station-hosted emulator, or a computer's own emulator or phone (status lists them). Use start, then alternate observe and bounded actions, and always end the lease. A phone is a person's: it takes no input while locked (ask its owner to unlock it) and is used only for what they asked.",
       &__MODULE__.android/2, @normal_auto_wait_seconds, @worker_role_opts},
      {"env.screen",
       "Lease and operate one booted iOS Simulator of a computer (status lists them, as simulator:<udid>, the screen id of a comma:screen link). Use start, then alternate observe and bounded actions in the latest screenshot's pixels, and always end the lease. The computer's owner allows this chat on a card the first time; a person driving the simulator in Comma comes first.",
       &__MODULE__.screen/2, @normal_auto_wait_seconds, @worker_role_opts}
    ]
  end

  # ---- env.copy (willow: internal/tools/copy.go) ----

  @doc false
  def copy(args, ctx) do
    try do
      src_env = copy_target!(args, "src")
      src_path = required_arg(args, "src_path")
      dst_env = copy_target!(args, "dst")
      dst_path = required_arg(args, "dst_path")

      if src_env != "vfs" or dst_env != "vfs" do
        remote_ids =
          for %{device_id: id} <- [src_env, dst_env], do: id

        VoiceDevicePolicy.authorize!(ctx, device_ids: remote_ids)
      end

      src_agent_arg = arg(args, "src_agent_id")
      dst_agent_arg = arg(args, "dst_agent_id")

      validate_copy_qualifier!("src_agent_id", src_agent_arg, "src_environment", src_env)
      validate_copy_qualifier!("dst_agent_id", dst_agent_arg, "dst_environment", dst_env)

      # A supplied id equal to the caller behaves as if absent.
      src_agent_id = resolve_copy_agent!(ctx, src_agent_arg)
      dst_agent_id = resolve_copy_agent!(ctx, dst_agent_arg)
      src_peer? = src_agent_id != ctx.agent_id
      dst_peer? = dst_agent_id != ctx.agent_id

      if src_peer? or dst_peer? do
        # ANY vfs side in a cross-agent copy must be a normal workspace path —
        # not just the peer side. runtime/skill mounts are caller-local
        # (RuntimeFiles/SkillStore backed), so the cross-agent code paths talk
        # to the shared-ref manifest directly and would bypass the read-only
        # runtime guard and skill-write authorization that the equivalent local
        # copy applies via FileBackend. Reject those paths on both sides.
        ensure_cross_agent_normal_path!("src_path", src_env, src_path)
        ensure_cross_agent_normal_path!("dst_path", dst_env, dst_path)

        # Peer-destination commits are idempotent on a deterministic operation
        # id derived from tool_call_id. Require it UP FRONT (before any body
        # I/O) so a missing id never drains the source or leaves an orphan blob
        # (Case C) before failing — mirroring deterministic_worker_id.
        operation_id = if dst_peer?, do: copy_operation_id!(ctx), else: nil

        copy_cross_agent(ctx, %{
          src_env: src_env,
          src_path: src_path,
          dst_env: dst_env,
          dst_path: dst_path,
          src_agent_id: src_agent_id,
          dst_agent_id: dst_agent_id,
          dst_peer?: dst_peer?,
          operation_id: operation_id,
          src_agent_arg: src_agent_arg,
          dst_agent_arg: dst_agent_arg
        })
      else
        copy_local(ctx, src_env, src_path, dst_env, dst_path, src_agent_arg, dst_agent_arg)
      end
    catch
      {:vm_copy_error, result} -> result
    end
  end

  # Original copy behavior (no peer qualifier, or a qualifier resolving to the
  # caller). Byte-identical when neither id is supplied — `put_optional_nonblank`
  # drops the blank echoes.
  defp copy_local(ctx, src_env, src_path, dst_env, dst_path, src_agent_arg, dst_agent_arg) do
    if src_env == "vfs" and dst_env == "vfs" do
      case FileBackend.prepare_copy(ctx, src_path, dst_path) do
        {:ok, events, size} ->
          {copy_result(src_path, dst_path, size, src_agent_arg, dst_agent_arg), events}

        {:error, :not_found} ->
          raise("copy: no such file: #{src_path}")

        {:error, reason} ->
          raise("copy: #{inspect(reason)}")
      end
    else
      stream_copy(
        ctx,
        read_copy_source(ctx, src_env, src_path),
        src_path,
        dst_env,
        dst_path,
        src_agent_arg,
        dst_agent_arg
      )
    end
  end

  # Shared counted/verified streaming copy into a copy destination (remote env
  # or caller vfs). `source` is the `{stream, reported_size}` pair from a
  # copy-source reader.
  defp stream_copy(
         ctx,
         {stream, reported_size},
         src_path,
         dst_env,
         dst_path,
         src_agent_id,
         dst_agent_id
       ) do
    {stream, count_fn} = counted_stream(stream)
    {events, written_size} = write_copy_destination(ctx, dst_env, dst_path, stream)
    sent_size = count_fn.()
    size = verified_copy_size(src_path, dst_path, sent_size, written_size, reported_size)
    content = copy_result(src_path, dst_path, size, src_agent_id, dst_agent_id)

    if events == [], do: content, else: {content, events}
  end

  # Case A: peer VFS→VFS (at least one side is a peer). Always stream into a
  # fresh isolated destination blob so agents never share blob refs across
  # workspace/tenant boundaries; commit to a peer destination, else return a
  # caller event.
  defp copy_cross_agent(ctx, %{src_env: "vfs", dst_env: "vfs"} = c) do
    entry =
      case AgentWorkspace.entry(c.src_agent_id, c.src_path) do
        {:ok, entry} -> entry
        {:error, :not_found} -> raise("copy: no such file: #{c.src_path}")
        {:error, reason} -> raise("copy: #{inspect(reason)}")
      end

    ensure_blob_ref!(entry, c.src_path)
    copy_cross_agent_isolated(ctx, c, entry)
  end

  # Case B: peer VFS source → remote destination (caller's env). Chunked stream.
  defp copy_cross_agent(ctx, %{src_env: "vfs"} = c) do
    stream_copy(
      ctx,
      peer_vfs_source(c.src_agent_id, c.src_path),
      c.src_path,
      c.dst_env,
      c.dst_path,
      c.src_agent_arg,
      c.dst_agent_arg
    )
  end

  # Case C: remote source (caller's env) → peer VFS destination. Chunked stream
  # into a fresh blob, then a cross-agent manifest commit.
  defp copy_cross_agent(ctx, %{dst_env: "vfs"} = c) do
    # Refuse before any bytes are stored, not only at the commit.
    SalixAgent.Tools.Memory.authorize_events!(
      [%{"type" => "vfs_write", "path" => c.dst_path}],
      ctx
    )

    {stream, reported_size} = read_copy_source(ctx, c.src_env, c.src_path)
    {stream, count_fn} = counted_stream(stream)

    ref =
      case Blob.put_stream(c.dst_agent_id, stream) do
        {:ok, ref} -> ref
        {:error, reason} -> raise("write destination: #{inspect(reason)}")
      end

    sent_size = count_fn.()
    size = verified_copy_size(c.src_path, c.dst_path, sent_size, ref.size, reported_size)
    {:ok, event} = AgentWorkspace.prepare_write_ref(c.dst_path, ref)

    content =
      copy_result(c.src_path, c.dst_path, size, c.src_agent_arg, c.dst_agent_arg)

    commit_peer_copy!(ctx, c, event, size)
    content
  end

  defp copy_cross_agent_isolated(ctx, c, entry) do
    if c.dst_peer? do
      SalixAgent.Tools.Memory.authorize_events!(
        [%{"type" => "vfs_write", "path" => c.dst_path}],
        ctx
      )
    end

    event =
      case AgentWorkspace.prepare_isolated_copy_entry(
             c.src_agent_id,
             c.dst_agent_id,
             c.dst_path,
             entry
           ) do
        {:ok, prepared} -> prepared
        {:error, :not_found} -> raise("copy: no such file: #{c.src_path}")
        {:error, reason} -> raise("copy: #{inspect(reason)}")
      end

    size = event["size"]
    content = copy_result(c.src_path, c.dst_path, size, c.src_agent_arg, c.dst_agent_arg)

    if c.dst_peer? do
      commit_peer_isolated_copy!(ctx, c, event, size)
      content
    else
      {content, [event]}
    end
  end

  defp commit_peer_isolated_copy!(ctx, c, event, size) do
    billing_context =
      Map.get(ctx, :billing_context) || Map.get(ctx, "billing_context") || %{}

    result_summary = %{
      "src_path" => c.src_path,
      "dst_path" => c.dst_path,
      "size" => size,
      "copied" => true
    }

    case AgentActor.commit_workspace_operation(
           c.dst_agent_id,
           c.operation_id,
           result_summary,
           [event],
           billing_context: billing_context,
           entrypoint: "storage_write",
           actor_type: "tool"
         ) do
      {:ok, _result} ->
        :ok

      {:error, reason} ->
        if provably_uncommitted_copy_error?(reason) do
          _ = AgentWorkspace.discard_prepared_write(event)
        end

        raise("copy: commit to #{c.dst_agent_arg} failed: #{inspect(reason)}")
    end
  end

  defp provably_uncommitted_copy_error?(:uuid_mismatch), do: true
  defp provably_uncommitted_copy_error?({:bad_request, _}), do: true
  defp provably_uncommitted_copy_error?(:precondition_failed), do: true
  defp provably_uncommitted_copy_error?(:destination_exists), do: true
  defp provably_uncommitted_copy_error?(:hash_mismatch), do: true
  defp provably_uncommitted_copy_error?(_reason), do: false

  defp validate_copy_qualifier!(_ref_key, "", _env_key, _env), do: :ok
  defp validate_copy_qualifier!(_ref_key, _ref, _env_key, "vfs"), do: :ok

  defp validate_copy_qualifier!(ref_key, _ref, env_key, _env),
    do: raise("#{ref_key} is only valid when #{env_key} is vfs")

  defp ensure_cross_agent_normal_path!(path_key, "vfs", path) do
    unless FileBackend.normal_path?(path) do
      raise "cross-agent copy requires a normal workspace #{path_key}; runtime/skill mounts are caller-local: #{path}"
    end
  end

  defp ensure_cross_agent_normal_path!(_path_key, _env, _path), do: :ok

  defp resolve_copy_agent!(ctx, ""), do: ctx.agent_id

  defp resolve_copy_agent!(ctx, agent_id) do
    case resolve_group_agent_id(ctx.agent_id, agent_id) do
      {:ok, target} ->
        target["agent_id"]

      {:error, reason} ->
        raise "env.copy failed for agent_id #{inspect(agent_id)}: #{inspect(reason)}. Use a valid group-local agents[].agent_id value; call agent.list only if that id is unknown."
    end
  end

  defp ensure_blob_ref!(entry, path) do
    ref = entry["ref"] || entry[:ref]
    kind = if is_map(ref), do: ref["kind"] || ref[:kind]

    unless kind == "blob" do
      raise("copy: unsupported ref kind for #{path}: #{inspect(kind)}")
    end
  end

  defp peer_vfs_source(agent_id, path),
    do: copy_source_stream(AgentWorkspace.stream(agent_id, path), path)

  defp commit_peer_copy!(ctx, c, event, size) do
    # A copy into a peer's VFS commits here rather than as one of this call's
    # events, so it answers to the Group's memory writers itself.
    SalixAgent.Tools.Memory.authorize_events!([event], ctx)

    billing_context =
      Map.get(ctx, :billing_context) || Map.get(ctx, "billing_context") || %{}

    result_summary = %{
      "src_path" => c.src_path,
      "dst_path" => c.dst_path,
      "size" => size,
      "copied" => true
    }

    case AgentActor.commit_workspace_operation(
           c.dst_agent_id,
           c.operation_id,
           result_summary,
           [event],
           billing_context: billing_context,
           entrypoint: "storage_write",
           actor_type: "tool"
         ) do
      {:ok, _result} ->
        :ok

      {:error, reason} ->
        raise("copy: commit to #{c.dst_agent_arg} failed: #{inspect(reason)}")
    end
  end

  defp copy_operation_id!(ctx) do
    "env.copy-" <>
      deterministic_tool_digest!(
        ctx,
        "env.copy",
        [],
        "env.copy requires tool_call_id for cross-agent idempotency"
      )
  end

  defp copy_source_stream(result, path) do
    case result do
      {:ok, stream, size} -> {stream, size}
      {:error, :not_found} -> raise("read source: no such file: #{path}")
      {:error, reason} -> raise("read source: #{inspect(reason)}")
    end
  end

  defp copy_result(src_path, dst_path, size, src_agent_id, dst_agent_id) do
    %{
      "src_path" => src_path,
      "dst_path" => dst_path,
      "size" => size,
      "copied" => true
    }
    |> put_optional_nonblank("src_agent_id", src_agent_id)
    |> put_optional_nonblank("dst_agent_id", dst_agent_id)
    |> Jason.encode!()
  end

  defp read_copy_source(ctx, "vfs", path),
    do: copy_source_stream(FileBackend.stream(ctx, path), path)

  defp read_copy_source(ctx, env, path) do
    case env_dispatch(ctx, env, :read_stream, [path]) do
      {:ok, stream, size} ->
        {stream, size}

      {:error, :no_environment} ->
        unavailable!("env.copy", ctx, env)

      {:error, %{"error_class" => _} = error} ->
        vm_copy_error!(error)

      {:error, {class, metadata}} when class in @vm_lifecycle_error_classes ->
        vm_copy_error!(vm_lifecycle_error(class, metadata))

      {:error, reason} ->
        raise("read stream: #{inspect(reason)}")
    end
  end

  defp write_copy_destination(ctx, "vfs", path, stream) do
    case FileBackend.prepare_write_stream(ctx, path, stream) do
      # The Drive mount applies its write as the tool runs and leaves no
      # journal event; its size is the source's.
      {:ok, nil} -> {[], nil}
      {:ok, event} -> {[event], event["size"]}
      {:error, reason} -> raise("write destination: #{inspect(reason)}")
    end
  end

  defp write_copy_destination(ctx, env, path, stream) do
    case env_dispatch(ctx, env, :write_stream, [path, stream]) do
      {:ok, result} ->
        {[], write_stream_result_size(result)}

      {:error, :no_environment} ->
        unavailable!("env.copy", ctx, env)

      {:error, %{"error_class" => _} = error} ->
        vm_copy_error!(error)

      {:error, {class, metadata}} when class in @vm_lifecycle_error_classes ->
        vm_copy_error!(vm_lifecycle_error(class, metadata))

      {:error, reason} ->
        raise("write stream: #{inspect(reason)}")
    end
  end

  defp verified_copy_size(src_path, dst_path, sent_size, written_size, reported_size) do
    if is_integer(written_size) and written_size != sent_size do
      raise(
        "copy: wrote #{written_size} bytes to #{dst_path}, but read #{sent_size} bytes from #{src_path}"
      )
    end

    written_size || sent_size || reported_size
  end

  defp write_stream_result_size(%{"size" => size}) when is_integer(size), do: size

  defp write_stream_result_size(%{"size" => size}) when is_binary(size) do
    case Integer.parse(size) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  defp write_stream_result_size(_result), do: nil

  defp counted_stream(stream) do
    counter = :atomics.new(1, signed: false)

    counted =
      Stream.map(stream, fn chunk ->
        chunk = IO.iodata_to_binary(chunk)
        :atomics.add(counter, 1, byte_size(chunk))
        chunk
      end)

    {counted, fn -> :atomics.get(counter, 1) end}
  end

  defp list_agents_group_id(agent_id) do
    case OAuthStore.agent_oauth_context(agent_id) do
      {:ok, %{group_id: group_id}} when is_binary(group_id) and group_id != "" ->
        {:ok, group_id}

      {:ok, %{"group_id" => group_id}} when is_binary(group_id) and group_id != "" ->
        {:ok, group_id}

      _ ->
        list_agents_group_id_from_record(agent_id)
    end
  end

  defp list_agents_group_id_from_record(agent_id) do
    with {:ok, %{"group_id" => group_id}} when is_binary(group_id) and group_id != "" <-
           AgentControl.get_record(agent_id) do
      {:ok, group_id}
    else
      _ -> {:error, :group_scope_unavailable}
    end
  end

  defp resolve_group_agent_id(caller_agent_id, target_agent_id) do
    target_agent_id = String.trim(to_string(target_agent_id || ""))

    with {:ok, group_id} <- list_agents_group_id(caller_agent_id),
         true <- Ids.valid_agent_id_for_group?(target_agent_id, group_id),
         {:ok, record} <- AgentControl.get_record(target_agent_id) do
      if record["agent_id"] == target_agent_id and record["group_id"] == group_id and
           not AgentControl.archived?(record) and
           record["status"] not in ["cancelled", "failed"] do
        {:ok, record}
      else
        {:error, :not_found}
      end
    else
      false -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  # ---- device discovery ----

  @doc false
  def list_devices(args, ctx) do
    VoiceDevicePolicy.authorize!(ctx)
    limit = raw(args, "limit") || 20

    unless is_integer(limit) and limit >= 1 and limit <= 100,
      do: raise("limit must be an integer between 1 and 100")

    cursor = arg(args, "cursor")
    opts = if cursor == "", do: [limit: limit], else: [limit: limit, cursor: cursor]

    case EnvDispatch.list_devices(ctx.agent_id, opts) do
      {:ok, page} -> Jason.encode!(page)
      {:error, reason} -> raise "device.list failed: #{inspect(reason)}"
    end
  end

  @doc false
  def get_device(args, ctx) do
    device_id = required_arg(args, "device_id")
    VoiceDevicePolicy.authorize!(ctx, device_ids: [device_id])

    case EnvDispatch.get_device(ctx.agent_id, device_id) do
      {:ok, entry} ->
        Jason.encode!(entry)

      {:error, :not_found} ->
        device_lookup_failure(
          device_id,
          "device_not_found",
          "This device was not found in the current workspace. " <>
            "Tell the user it is no longer available here. " <>
            "This is a missing device record, not an offline connection or a read-only permission issue. " <>
            "Use device.list to find current devices and confirm the intended target. " <>
            "Do not use its previous status or ask the user to change permissions on this missing device."
        )

      {:error, _reason} ->
        device_lookup_failure(
          device_id,
          "device_lookup_failed",
          "The device lookup failed. Its current state is unknown. " <>
            "Retry the lookup before giving device-specific instructions. " <>
            "Do not report the device as disconnected, missing, or permission-blocked from this error."
        )
    end
  end

  defp device_lookup_failure(device_id, code, message) do
    content = Jason.encode!(%{"device_id" => device_id, "code" => code, "message" => message})
    {:tool_failure, content, code, "user_reportable", message, []}
  end

  # Deterministic 24-hex digest over the calling tool invocation
  # (`tool:extra…:agent:session:tool_call_id`), for idempotent tool-created
  # resources. Raises `missing_message` when ctx carries no tool_call_id.
  defp deterministic_tool_digest!(ctx, tool, extra_parts, missing_message) do
    tool_call_id =
      ctx
      |> Map.get(:tool_call_id, Map.get(ctx, "tool_call_id", ""))
      |> to_string()
      |> String.trim()

    if tool_call_id == "" do
      raise(missing_message)
    end

    raw =
      ([tool] ++
         extra_parts ++
         [
           Map.get(ctx, :agent_id) || Map.get(ctx, "agent_id"),
           Map.get(ctx, :session_id) || Map.get(ctx, "session_id"),
           tool_call_id
         ])
      |> Enum.map(&to_string/1)
      |> Enum.join(":")

    :sha256
    |> :crypto.hash(raw)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 24)
  end

  # ---- env.exec (willow: internal/tools/exec.go) ----

  @doc false
  def exec(args, ctx) do
    VoiceDevicePolicy.authorize!(ctx)
    environment = arg(args, "environment")
    command = arg(args, "command")
    description = normalize_exec_description(arg(args, "description"))

    if environment == "" or environment == "vfs", do: raise("exec requires a remote environment")
    if command == "", do: raise("'command' is required")
    target = exec_target!(args, environment, ctx)
    VoiceDevicePolicy.authorize!(ctx, device_ids: [target.device_id])

    {opts, credentials} =
      %{
        "description" => description,
        "timeout" => raw(args, "timeout") || 120,
        "wait_for_vm" => true
      }
      |> then(fn m ->
        wd = arg(args, "working_dir")
        if wd == "", do: m, else: Map.put(m, "working_dir", wd)
      end)
      |> then(fn m ->
        shell = arg(args, "shell")
        if shell == "", do: m, else: Map.put(m, "shell", shell)
      end)
      |> merge_credential_env(args, ctx)

    case env_dispatch(ctx, target, :exec, [command, opts]) do
      {:ok, result} when is_map(result) ->
        result |> SalixAgent.OAuthCredentials.redact(credentials) |> Jason.encode!()

      {:ok, result} when is_binary(result) ->
        SalixAgent.OAuthCredentials.redact(result, credentials)

      {:error, %{"error_class" => _} = error} ->
        Jason.encode!(vm_error_result(error))

      {:error, {class, metadata}} when class in @vm_lifecycle_error_classes ->
        Jason.encode!(vm_error_result(vm_lifecycle_error(class, metadata)))

      {:error, :no_environment} ->
        unavailable!("env.exec", ctx, target)

      {:error, {:permission_required, message}} when is_binary(message) ->
        raise message

      {:error, reason} ->
        raise "exec failed: #{inspect(reason)}"
    end
  end

  # ---- env.process_* ----

  @doc false
  def process_list(args, ctx) do
    VoiceDevicePolicy.authorize!(ctx)
    environment = arg(args, "environment")

    if environment == "" or environment == "vfs",
      do: raise("process_list requires a remote environment")

    target = environment_target!(args, environment)
    VoiceDevicePolicy.authorize!(ctx, device_ids: [target.device_id])

    case env_dispatch(ctx, target, :process_list, []) do
      {:ok, result} ->
        Jason.encode!(result)

      {:error, %{"error_class" => _} = error} ->
        Jason.encode!(vm_error_result(error))

      {:error, {class, metadata}} when class in @vm_lifecycle_error_classes ->
        Jason.encode!(vm_error_result(vm_lifecycle_error(class, metadata)))

      {:error, :no_environment} ->
        unavailable!("env.process_list", ctx, environment_target!(args, environment))

      {:error, reason} ->
        raise "process_list failed: #{inspect(reason)}"
    end
  end

  @doc false
  def process_write(args, ctx) do
    VoiceDevicePolicy.authorize!(ctx)
    environment = arg(args, "environment")
    process_name = arg(args, "process_name")
    data = arg(args, "data")

    if environment == "" or environment == "vfs",
      do: raise("process_write requires a remote environment")

    if process_name == "", do: raise("'process_name' is required")

    target = environment_target!(args, environment)
    VoiceDevicePolicy.authorize!(ctx, device_ids: [target.device_id])

    opts =
      %{}
      |> put_optional("append_newline", bool_opt(raw(args, "append_newline")))

    case env_dispatch(ctx, target, :process_write, [
           process_name,
           data,
           opts
         ]) do
      {:ok, result} ->
        Jason.encode!(result)

      {:error, %{"error_class" => _} = error} ->
        Jason.encode!(vm_error_result(error))

      {:error, {class, metadata}} when class in @vm_lifecycle_error_classes ->
        Jason.encode!(vm_error_result(vm_lifecycle_error(class, metadata)))

      {:error, :no_environment} ->
        unavailable!("env.process_write", ctx, environment_target!(args, environment))

      {:error, reason} ->
        raise "process_write failed: #{inspect(reason)}"
    end
  end

  @doc false
  def process_tail(args, ctx) do
    VoiceDevicePolicy.authorize!(ctx)
    environment = arg(args, "environment")
    process_name = arg(args, "process_name")

    if environment == "" or environment == "vfs",
      do: raise("process_tail requires a remote environment")

    if process_name == "", do: raise("'process_name' is required")

    target = environment_target!(args, environment)
    VoiceDevicePolicy.authorize!(ctx, device_ids: [target.device_id])

    opts =
      %{}
      |> put_optional("from_offset", int_opt(raw(args, "from_offset")))
      |> put_optional("max_bytes", int_opt(raw(args, "max_bytes")))
      |> put_optional("tail_bytes", int_opt(raw(args, "tail_bytes")))
      |> put_optional("wait_seconds", int_opt(raw(args, "wait_seconds")))

    case env_dispatch(ctx, target, :process_tail, [
           process_name,
           opts
         ]) do
      {:ok, result} ->
        Jason.encode!(result)

      {:error, %{"error_class" => _} = error} ->
        Jason.encode!(vm_error_result(error))

      {:error, {class, metadata}} when class in @vm_lifecycle_error_classes ->
        Jason.encode!(vm_error_result(vm_lifecycle_error(class, metadata)))

      {:error, :no_environment} ->
        unavailable!("env.process_tail", ctx, environment_target!(args, environment))

      {:error, reason} ->
        raise "process_tail failed: #{inspect(reason)}"
    end
  end

  defp vm_lifecycle_error(class, metadata) do
    metadata = if is_map(metadata), do: metadata, else: %{"reason" => inspect(metadata)}

    metadata
    |> Map.put("error_class", Atom.to_string(class))
    |> Map.put_new("message", Atom.to_string(class))
    |> Map.put_new("retryable", true)
  end

  defp vm_error_result(error) do
    %{
      "ok" => false,
      "error_class" => error["error_class"],
      "reason" => error["reason"],
      "message" => error["message"] || error["error_class"],
      "retryable" => error["retryable"] == true,
      "env_id" => error["env_id"],
      "sandbox_id" => error["sandbox_id"],
      "connection_generation" => error["connection_generation"]
    }
  end

  defp vm_copy_error!(error), do: throw({:vm_copy_error, Jason.encode!(vm_error_result(error))})

  # willow oauth.Resolveenv.execCredentials: resolve credential_env references into
  # the env map forwarded to the connector and STRIP credential_env from the
  # forwarded params (the connector never sees the references). Absent
  # credential_env → params pass through unchanged; an explicitly empty array
  # is a no-op. Resolved values win over any caller-supplied env entries.
  # Also returns the resolved values that are secrets, which the result must
  # not show.
  defp merge_credential_env(opts, args, ctx) do
    case raw(args, "credential_env") do
      nil ->
        {opts, []}

      entries ->
        case SalixAgent.OAuthCredentials.resolve_for_command(ctx, ctx.agent_id, entries) do
          {:ok, resolved, _secrets} when map_size(resolved) == 0 ->
            {opts, []}

          {:ok, resolved, secrets} ->
            {Map.put(opts, "env", Map.merge(base_env(args), resolved)), secrets}

          {:error, message} ->
            raise message
        end
    end
  end

  # Willow merges resolved values into the request's existing env map; the
  # env.exec schema declares no env property, so this is normally empty.
  defp base_env(args) do
    case raw(args, "env") do
      env when is_map(env) -> Map.new(env, fn {k, v} -> {to_string(k), to_string(v)} end)
      _ -> %{}
    end
  end

  defp normalize_exec_description(raw) do
    case SalixAgent.Tools.Schemas.normalize_exec_description(raw) do
      "" -> raise "'description' is required"
      desc -> desc
    end
  end

  # ---- env.computer_use (willow: internal/tools/computer_use.go) ----

  @doc false
  def computer_use(args, ctx) do
    VoiceDevicePolicy.authorize!(ctx)
    action = String.trim(arg(args, "action"))
    if action == "", do: raise("'action' is required")

    if action == "help" do
      Jason.encode!(%{"result" => computer_use_mode_overview()})
    else
      reject_comma_self_target!(raw(args, "args"))
      target = single_device_env_target!(ctx, "env.computer_use", args)

      payload =
        %{"environment" => target.environment_id, "action" => action}
        |> then(fn m ->
          thinking = String.trim(arg(args, "thinking"))
          if thinking == "", do: m, else: Map.put(m, "thinking", thinking)
        end)
        |> then(fn m ->
          case raw(args, "args") do
            nil -> m
            inner -> Map.put(m, "args", inner)
          end
        end)
        |> force_direct_screen(ctx)

      case begin_direct_screen_call(payload, action, ctx, target) do
        {:deferred_to_drain} ->
          Jason.encode!(%{"result" => "session closing after in-flight actions finish"})

        {:already_closed} ->
          Jason.encode!(%{"result" => "session already ended"})

        {:dispatch, payload, lease_token, call_kind} ->
          result =
            try do
              env_dispatch(ctx, target, :computer_use, [payload])
            catch
              kind, reason ->
                SalixAgent.DirectScreenComputerUse.finish_call(lease_token, :unknown)
                :erlang.raise(kind, reason, __STACKTRACE__)
            end

          if lease_token != nil do
            outcome = classify_direct_screen_outcome(call_kind, result)
            SalixAgent.DirectScreenComputerUse.finish_call(lease_token, outcome)
          end

          case result do
            {:ok, response} when is_map(response) ->
              computer_use_result(action, response, target, ctx)

            {:error, :no_environment} ->
              unavailable!("env.computer_use", ctx, target)

            {:error, reason} ->
              raise "computer_use failed: #{inspect(reason)}"
          end
      end
    end
  end

  defp reject_comma_self_target!(inner) when is_map(inner) do
    apps =
      [inner["app"] | List.wrap(inner["apps"])]
      |> Enum.filter(&is_binary/1)

    if Enum.any?(apps, &comma_self_target?/1) do
      raise "computer_use_self_target: env.computer_use cannot automate Comma itself. " <>
              "Use env.exec with `comma run` / `comma call in-app-browser` for web tasks in Comma's in-app browser, " <>
              "or `comma call <module>` for Comma settings."
    end

    :ok
  end

  defp reject_comma_self_target!(_inner), do: :ok

  @comma_self_targets MapSet.new([
                        "comma",
                        "comma desktop",
                        "comma staging",
                        "comma beta",
                        "comma dev",
                        "comma canary",
                        "surf.comma.desktop",
                        "surf.comma.desktop.staging",
                        "surf.comma.desktop.dev",
                        "surf.cue.desktop",
                        "surf.cue.desktop.staging",
                        "surf.cue.desktop.dev",
                        "surf.cue.comma"
                      ])

  defp comma_self_target?(name) when is_binary(name) do
    normalized =
      name
      |> String.trim()
      |> String.downcase()
      |> String.trim_trailing(".app")

    MapSet.member?(@comma_self_targets, normalized)
  end

  # A device hint grants no access. Check ownership before reading its environments.
  defp single_device_env_target!(ctx, tool, args) do
    device_id = required_arg(args, "device_id")
    VoiceDevicePolicy.authorize!(ctx, device_ids: [device_id])
    station = SalixAgent.Stations.station_id(%{device_id: device_id})

    if station && tool == "device.find_files" do
      raise "find_files_unsupported: a station of the Workspace does not support device.find_files"
    end

    target = %{device_id: device_id, environment_id: String.trim(arg(args, "environment"))}

    # Stations reject computer_use at dispatch.
    if station || target.environment_id != "" do
      target
    else
      device =
        case EnvDispatch.get_device(ctx.agent_id, device_id) do
          {:ok, device} -> device
          {:error, _} -> unavailable!(tool, ctx, target)
        end

      case device_environments(tool, device["environments"] || []) do
        {_name, [id]} ->
          %{target | environment_id: id}

        {name, []} ->
          raise ~s|tool "#{tool}": device #{device_id} has no #{name}|

        {name, [_ | _] = ids} ->
          raise ~s|tool "#{tool}": device #{device_id} has several #{name}s (#{Enum.join(ids, ", ")}); pass environment|
      end
    end
  end

  defp device_environments("env.computer_use", environments) do
    ids =
      for %{"environment_id" => id, "capabilities" => %{"computer_use_tool" => true}}
          when is_binary(id) and id != "" <- environments,
          do: id

    {"computer_use environment", ids}
  end

  defp device_environments("device.find_files", environments) do
    ids =
      for %{"environment_id" => id} when is_binary(id) and id not in ["", "vfs"] <- environments,
          uniq: true,
          do: id

    {"environment", ids}
  end

  # Phone and Quick CUA (QCC) calls act on the person's physical screen: they never start the Notch virtual
  # desktop, whatever the model passed, and use their own daemon session so they never join (or end) a chat's
  # virtual-desktop session of the same agent. Only a Comma chat's Computer Use follows the desktop's preference.
  @direct_screen_actions ~w(start get_app_state script mode_help)

  defp force_direct_screen(%{"action" => action} = payload, ctx) do
    case SalixStore.VoiceDevicePolicy.direct_screen(ctx) do
      false ->
        payload

      true ->
        payload
        |> Map.put("session_scope", "direct-screen")
        |> put_physical_screen(String.replace(action, "-", "_") in @direct_screen_actions)

      :ambiguous ->
        raise "computer_use: this call answers both a voice call and a chat; name the request it answers"
    end
  end

  defp put_physical_screen(payload, false), do: payload

  defp put_physical_screen(payload, true) do
    case payload["args"] do
      args when is_map(args) or is_nil(args) ->
        args = Map.delete(args || %{}, :virtual_desktop)
        Map.put(payload, "args", Map.put(args, "virtual_desktop", false))

      _ ->
        raise "'args' must be a JSON object"
    end
  end

  @direct_screen_end_actions ~w(end stop)
  @direct_screen_passive_actions ~w(
    help mode_help status permissions_status list_apps list_applications list_windows
    read_image open_permission_flow
  )

  defp direct_screen_session_id(%{"session_scope" => "direct-screen"}, ctx) when is_map(ctx) do
    case Map.get(ctx, :session_id) || Map.get(ctx, "session_id") do
      id when is_binary(id) and id != "" -> id
      _ -> nil
    end
  end

  defp direct_screen_session_id(_payload, _ctx), do: nil

  defp direct_screen_call_kind(action) do
    normalized = action |> String.replace("-", "_") |> String.downcase()

    cond do
      normalized in @direct_screen_end_actions -> :end
      normalized in @direct_screen_passive_actions -> :passive
      true -> :activating
    end
  end

  @max_direct_screen_reconciles 8

  defp begin_direct_screen_call(payload, action, ctx, target) do
    cond do
      target.environment_id == "" or SalixAgent.Stations.station_id(target) != nil ->
        {:dispatch, payload, nil, :passive}

      true ->
        case direct_screen_session_id(payload, ctx) do
          nil ->
            {:dispatch, payload, nil, :passive}

          session_id ->
            kind = direct_screen_call_kind(action)

            actor_opts =
              case Map.get(ctx, :session_actor_pid) do
                pid when SystemsRuntime.Proc.is_process(pid) -> [actor_pid: pid]
                _ -> []
              end

            begin_result =
              SalixAgent.DirectScreenComputerUse.begin_call(
                ctx.agent_id,
                session_id,
                target,
                kind,
                actor_opts
              )

            resolve_direct_screen_begin(
              begin_result,
              payload,
              session_id,
              ctx,
              target,
              kind,
              0
            )
        end
    end
  end

  defp resolve_direct_screen_begin(
         {:ok, :deferred_to_drain},
         _payload,
         _session_id,
         _ctx,
         _target,
         _kind,
         _attempts
       ),
       do: {:deferred_to_drain}

  defp resolve_direct_screen_begin(
         {:ok, :already_closed},
         _payload,
         _session_id,
         _ctx,
         _target,
         _kind,
         _attempts
       ),
       do: {:already_closed}

  defp resolve_direct_screen_begin(
         {:ok, lease_scope, lease_token},
         payload,
         _session_id,
         _ctx,
         _target,
         kind,
         _attempts
       ),
       do: {:dispatch, Map.put(payload, "session_scope", lease_scope), lease_token, kind}

  defp resolve_direct_screen_begin(
         {:reconcile_first, old_scope, reconcile_token},
         payload,
         session_id,
         ctx,
         target,
         kind,
         attempts
       )
       when attempts < @max_direct_screen_reconciles do
    reconcile_payload = %{
      "environment" => target.environment_id,
      "action" => "end",
      "session_scope" => old_scope
    }

    reconcile_result =
      try do
        env_dispatch(ctx, target, :computer_use, [reconcile_payload])
      catch
        kind_err, reason ->
          SalixAgent.DirectScreenComputerUse.finish_call(reconcile_token, :unknown)
          :erlang.raise(kind_err, reason, __STACKTRACE__)
      end

    outcome = classify_direct_screen_outcome(:end, reconcile_result)

    next =
      SalixAgent.DirectScreenComputerUse.finish_reconcile_and_begin(reconcile_token, outcome)

    resolve_direct_screen_begin(next, payload, session_id, ctx, target, kind, attempts + 1)
  end

  defp resolve_direct_screen_begin(
         {:reconcile_first, _old_scope, reconcile_token},
         _payload,
         _session_id,
         _ctx,
         _target,
         _kind,
         _attempts
       ) do
    SalixAgent.DirectScreenComputerUse.finish_call(reconcile_token, :unknown)

    raise "computer_use: direct-screen reconciliation budget reached; retry shortly"
  end

  defp resolve_direct_screen_begin(
         {:cancelled},
         _payload,
         _session_id,
         _ctx,
         _target,
         _kind,
         _attempts
       ) do
    raise "computer_use: direct-screen session was ended before starting"
  end

  defp resolve_direct_screen_begin(
         {:error, :reconcile_failed},
         _payload,
         _session_id,
         _ctx,
         _target,
         _kind,
         _attempts
       ) do
    raise "computer_use: previous direct-screen session could not be closed yet; retry once the device reconnects"
  end

  defp resolve_direct_screen_begin(
         {:error, :session_closing},
         _payload,
         _session_id,
         _ctx,
         _target,
         _kind,
         _attempts
       ) do
    raise "computer_use: direct-screen session is still closing; retry shortly"
  end

  defp resolve_direct_screen_begin(
         {:error, :reconcile_capacity_full},
         _payload,
         _session_id,
         _ctx,
         _target,
         _kind,
         _attempts
       ) do
    raise "computer_use: too many pending direct-screen closures on this device; retry once reconnected"
  end

  defp resolve_direct_screen_begin(
         {:error, :tracker_unavailable},
         _payload,
         _session_id,
         _ctx,
         _target,
         :activating,
         _attempts
       ) do
    raise "computer_use: direct-screen session tracker unavailable; retry shortly"
  end

  defp resolve_direct_screen_begin(
         {:error, :tracker_unavailable},
         _payload,
         _session_id,
         _ctx,
         _target,
         :end,
         _attempts
       ) do
    raise "computer_use: direct-screen session tracker unavailable; retry end shortly"
  end

  defp resolve_direct_screen_begin(
         {:error, :tracker_unavailable},
         payload,
         session_id,
         _ctx,
         _target,
         :passive,
         _attempts
       ) do
    {:dispatch, Map.put(payload, "session_scope", "direct-screen:#{session_id}"), nil, :passive}
  end

  defp classify_direct_screen_outcome(:end, {:ok, %{"ok" => true}}), do: :ended

  defp classify_direct_screen_outcome(:end, {:ok, %{"ok" => false, "error" => error}}) do
    if SalixAgent.DirectScreenComputerUse.foreign_owner_error?(error), do: :ended, else: :unknown
  end

  defp classify_direct_screen_outcome(:end, _other), do: :unknown

  defp classify_direct_screen_outcome(:activating, {:ok, %{"ok" => true}}), do: :acquired

  defp classify_direct_screen_outcome(:activating, {:ok, %{"ok" => false} = response}) do
    if response["auto_started"] != true and definite_not_started_error?(response["error"]) do
      :not_started
    else
      :unknown
    end
  end

  defp classify_direct_screen_outcome(:activating, {:error, :no_environment}), do: :not_started
  defp classify_direct_screen_outcome(:activating, {:error, _reason}), do: :unknown
  defp classify_direct_screen_outcome(_kind, _result), do: :unknown

  defp definite_not_started_error?(error) when is_binary(error) do
    lower = String.downcase(error)

    Enum.any?(
      [
        "another session",
        "another task",
        "activate failed",
        "permission",
        "invalid",
        "unknown action",
        "no active session",
        "not supported",
        "session already ended",
        "stopped this computer use session"
      ],
      &String.contains?(lower, &1)
    )
  end

  defp definite_not_started_error?(_), do: false

  @max_inline_screenshot_bytes 512 * 1024
  @max_inline_screenshot_b64_bytes 4 * div(@max_inline_screenshot_bytes + 2, 3)

  # Mirrors willow's computerUseResultFromRaw: typed error → raise; image →
  # temporary device reference; result → {"result": ...};
  # else join message/mode/help/text; else echo the raw payload.
  defp computer_use_result(_action, payload, target, ctx) do
    cond do
      payload["ok"] == false and present?(payload["error"]) ->
        error = String.trim(payload["error"])

        if present?(payload["text"]) do
          raise "#{error}\n#{String.trim(payload["text"])}"
        else
          raise error
        end

      # The action already ran on the device: a model without image input still
      # gets a background state's accessibility tree, so it never retries it.
      present?(payload["image_path"]) and (present?(payload["text"]) or present?(payload["help"])) and
          !SalixAgent.MediaResolver.supports_images?(ctx.agent_id, ctx) ->
        Jason.encode!(%{"result" => String.trim(computer_use_state_text(payload))})

      present?(payload["image_path"]) ->
        if !SalixAgent.MediaResolver.supports_images?(ctx.agent_id, ctx),
          do: raise("computer_use screenshot requires an image-capable model")

        image = %{
          "type" => "image",
          "file_ref" => %{
            "device_id" => target.device_id,
            "environment_id" => target.environment_id,
            "path" => payload["image_path"]
          },
          "mime_type" => payload["image_content_type"],
          "size_bytes" => payload["image_size_bytes"],
          "width" => payload["image_width"],
          "height" => payload["image_height"]
        }

        maybe_prime_screenshot_cache(ctx, target, image, payload["inline_image_base64"])

        # A background-mode state carries the window's accessibility tree
        # (and authoritative help on auto-start) beside its screenshot.
        case computer_use_state_text(payload) do
          nil -> Jason.encode!([image])
          text -> Jason.encode!([%{"type" => "text", "text" => text}, image])
        end

      present?(payload["image_data_url"]) ->
        raise "computer_use station requires an update for device screenshot references"

      present?(payload["result"]) ->
        Jason.encode!(%{"result" => String.trim(payload["result"])})

      true ->
        parts =
          [
            trimmed(payload["message"]),
            if(present?(payload["mode"]), do: "Mode: #{payload["mode"]}"),
            if(present?(payload["help"]), do: "Help:\n" <> String.trim(payload["help"])),
            trimmed(payload["text"])
          ]
          |> Enum.reject(&is_nil/1)

        case parts do
          [] -> Jason.encode!(Map.drop(payload, ["inline_image_base64", "image_base64"]))
          parts -> Jason.encode!(%{"result" => Enum.join(parts, "\n\n")})
        end
    end
  end

  defp maybe_prime_screenshot_cache(ctx, target, image, encoded)
       when is_binary(encoded) and byte_size(encoded) > 0 and
              byte_size(encoded) <= @max_inline_screenshot_b64_bytes do
    with {:ok, body} <- Base.decode64(encoded),
         true <- byte_size(body) <= @max_inline_screenshot_bytes,
         true <- valid_declared_size?(image["size_bytes"], body),
         true <- valid_inline_image_magic?(body, image["mime_type"]) do
      SalixAgent.ImageRefs.prime_device_screenshot(ctx, target, image, body)
    else
      _ -> :ok
    end
  end

  defp maybe_prime_screenshot_cache(_ctx, _target, _image, _encoded), do: :ok

  defp valid_declared_size?(nil, _body), do: true

  defp valid_declared_size?(size, body) when is_integer(size) and size > 0,
    do: byte_size(body) == size

  defp valid_declared_size?(_, _), do: false

  defp valid_inline_image_magic?(<<0xFF, 0xD8, 0xFF, _::binary>>, "image/jpeg"), do: true

  defp valid_inline_image_magic?(
         <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, _::binary>>,
         "image/png"
       ),
       do: true

  defp valid_inline_image_magic?(_, _), do: false

  defp computer_use_state_text(payload) do
    case {present?(payload["help"]), present?(payload["text"])} do
      {true, true} -> "Help:\n" <> String.trim(payload["help"]) <> "\n\n" <> payload["text"]
      {true, false} -> "Help:\n" <> String.trim(payload["help"])
      {false, true} -> payload["text"]
      {false, false} -> nil
    end
  end

  # ---- device.screens ----

  # The station answers `screen_links` (systems/station/src/screens/links.ts):
  # what its owner's app could open now, each with its ready link. A station
  # from before it answers "unknown method".
  @doc false
  def screens(args, ctx) do
    VoiceDevicePolicy.authorize!(ctx)
    environment = required_arg(args, "environment")
    target = environment_target!(args, environment)
    VoiceDevicePolicy.authorize!(ctx, device_ids: [target.device_id])

    if SalixAgent.Stations.station_id(target),
      do:
        raise(
          "screens_unsupported: a station of the Workspace serves no screens to this conversation"
        )

    case EnvDispatch.request(ctx.agent_id, target, "screen_links", %{}) do
      {:ok, %{} = listed} ->
        Jason.encode!(%{"result" => listed})

      {:error, reason} ->
        raise screens_error(reason)
    end
  end

  defp screens_error(reason) do
    if String.contains?(inspect(reason), "unknown method"),
      do:
        "screens_unsupported: this computer's Comma app is too old to list its screens. " <>
          "Ask its owner to update Comma, and do not send screenshots in place of the screen.",
      else: "screens_unavailable: #{inspect(reason)}"
  end

  # ---- device.find_files ----

  @find_files_kinds ~w(any image document screenshot video audio)

  @doc false
  def find_files(args, ctx) do
    VoiceDevicePolicy.authorize!(ctx)
    target = single_device_env_target!(ctx, "device.find_files", args)
    params = build_find_files_params!(args)

    case EnvDispatch.request(ctx.agent_id, target, "find_files", params) do
      {:ok, %{} = found} ->
        Jason.encode!(%{"result" => found})

      {:error, reason} ->
        raise find_files_error(reason)
    end
  end

  defp build_find_files_params!(args) do
    %{}
    |> put_find_files_query!(Map.get(args, "query"))
    |> put_find_files_kind!(Map.get(args, "kind"))
    |> put_find_files_int!("recent_hours", Map.get(args, "recent_hours"), 1, 8760)
    |> put_find_files_int!("limit", Map.get(args, "limit"), 1, 20)
  end

  defp put_find_files_query!(params, nil), do: params

  defp put_find_files_query!(params, value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      String.contains?(value, <<0>>) -> raise("'query' must not contain NUL bytes")
      byte_size(trimmed) > 160 -> raise("'query' exceeds 160 bytes")
      trimmed == "" -> params
      true -> Map.put(params, "query", trimmed)
    end
  end

  defp put_find_files_query!(_params, _other), do: raise("'query' must be a string")

  defp put_find_files_kind!(params, nil), do: params
  defp put_find_files_kind!(params, ""), do: params

  defp put_find_files_kind!(params, value) when is_binary(value) do
    if value in @find_files_kinds,
      do: Map.put(params, "kind", value),
      else: raise("'kind' must be one of: #{Enum.join(@find_files_kinds, ", ")}")
  end

  defp put_find_files_kind!(_params, _other),
    do: raise("'kind' must be one of: #{Enum.join(@find_files_kinds, ", ")}")

  defp put_find_files_int!(params, _key, nil, _min, _max), do: params

  defp put_find_files_int!(params, key, value, min, max)
       when is_integer(value) and value >= min and value <= max do
    Map.put(params, key, value)
  end

  defp put_find_files_int!(_params, key, _value, min, max),
    do: raise("'#{key}' must be an integer between #{min} and #{max}")

  defp find_files_error(reason) do
    text = inspect(reason)

    cond do
      String.contains?(text, "unknown method") ->
        "find_files_unsupported: this computer's Comma app is too old to search local files. " <>
          "Ask its owner to update Comma."

      String.contains?(text, "not permitted for a local_file_read") or
          String.contains?(text, "not permitted for a local-file-read") ->
        "find_files_unavailable: local file search was refused by this computer (either device Access is Off, " <>
          "or Comma is too old to allow find_files in Read mode). Ask its owner to set Access to Read or Full and update Comma; Full access is not required for file search."

      true ->
        "find_files_unavailable: #{text}"
    end
  end

  # ---- env.android ----

  # A computer's own phone (the `device` mode, systems/station/docs/android-screen.md) is
  # leased only once its owner allowed this Conversation: a `computer_use_start`
  # Capability Request with its card there. The station is told `consent` only
  # from that record; an Agent's own `consent` argument is dropped.
  @android_consent_capability "android_phone"
  @android_consent_ttl_seconds 600

  @doc false
  def android(args, ctx) do
    VoiceDevicePolicy.authorize!(ctx)
    environment = String.trim(arg(args, "environment"))
    action = String.trim(arg(args, "action"))
    if environment == "", do: raise("android requires a remote environment")
    if action == "", do: raise("'action' is required")
    target = environment_target!(args, environment)
    VoiceDevicePolicy.authorize!(ctx, device_ids: [target.device_id])

    payload =
      args
      |> Map.new(fn {key, value} -> {to_string(key), value} end)
      |> Map.delete("consent")
      |> then(fn p ->
        if is_map(p["args"]), do: Map.update!(p, "args", &drop_consent/1), else: p
      end)
      |> Map.put("environment", environment)
      |> Map.put("action", action)
      |> put_android_consent(action, target, ctx)

    case env_dispatch(ctx, target, :android, [payload]) do
      {:ok, %{"ok" => false, "error_code" => "android_consent_required"} = response} ->
        await_android_consent(response, target, ctx)

      {:ok, %{"ok" => false} = response} ->
        raise android_error(response)

      {:ok, %{"image_path" => path} = response} when is_binary(path) and path != "" ->
        android_image_result(response, target, ctx)

      {:ok, response} when is_map(response) ->
        response
        |> Map.drop(["image_data"])
        |> then(&Jason.encode!(%{"result" => &1}))

      {:error, reason} ->
        raise android_dispatch_error(reason)
    end
  end

  # ---- env.screen ----

  # A computer's own iOS Simulator (systems/station/docs/simulator-screen.md) is
  # leased only once the computer's owner allowed this Conversation, on the same
  # `computer_use_start` card a phone has (capability `ios_simulator`), which
  # only that owner answers. The station is told `consent` only from that
  # record; an Agent's own `consent` argument is dropped.
  @screen_consent_capability "ios_simulator"

  @doc false
  def screen(args, ctx) do
    VoiceDevicePolicy.authorize!(ctx)
    environment = String.trim(arg(args, "environment"))
    action = String.trim(arg(args, "action"))
    if environment == "", do: raise("screen requires a remote environment")
    if action == "", do: raise("'action' is required")
    target = environment_target!(args, environment)
    VoiceDevicePolicy.authorize!(ctx, device_ids: [target.device_id])

    payload =
      args
      |> Map.new(fn {key, value} -> {to_string(key), value} end)
      |> Map.delete("consent")
      |> then(fn p ->
        if is_map(p["args"]), do: Map.update!(p, "args", &drop_consent/1), else: p
      end)
      |> Map.put("environment", environment)
      |> Map.put("action", action)
      |> put_screen_consent(action, target, ctx)

    case env_dispatch(ctx, target, :screen, [payload]) do
      {:ok, %{"ok" => false, "error_code" => "screen_consent_required"} = response} ->
        await_consent(response, target, ctx, %{
          capability: @screen_consent_capability,
          tool: "env.screen",
          wait: "simulator consent",
          unavailable:
            "screen_consent_unavailable: a simulator is used only from a Comma conversation, where the computer's owner allows it",
          instructions:
            "This simulator runs on a person's computer. The Comma app shows its owner a card in this conversation to allow it. " <>
              "This call returns approved or denied; once approved, call env.screen start again."
        })

      {:ok, %{"ok" => false} = response} ->
        raise "#{response["error_code"] || "screen_action_failed"}: #{response["error"] || "the simulator action failed"}"

      {:ok, %{"image_path" => path} = response} when is_binary(path) and path != "" ->
        android_image_result(response, target, ctx)

      {:ok, response} when is_map(response) ->
        response
        |> Map.drop(["image_data"])
        |> then(&Jason.encode!(%{"result" => &1}))

      {:error, reason} ->
        raise screen_dispatch_error(reason)
    end
  end

  defp put_screen_consent(payload, "start", target, ctx) do
    device = payload["target"] || get_in(payload, ["args", "target"])

    if is_binary(device) and consented?(ctx, @screen_consent_capability, target.device_id, device),
      do: Map.put(payload, "consent", true),
      else: payload
  end

  defp put_screen_consent(payload, _action, _target, _ctx), do: payload

  defp screen_dispatch_error(:screen_capability_missing),
    do:
      "screen_capability_missing: Comma on this computer is from before agents could use its simulators; ask its owner to update Comma there"

  defp screen_dispatch_error(reason) when reason in [:screen_not_authorized],
    do: Atom.to_string(reason)

  defp screen_dispatch_error(:timeout), do: "screen_transport_ambiguous: timeout"
  defp screen_dispatch_error(:disconnected), do: "screen_transport_ambiguous: disconnected"
  defp screen_dispatch_error(_reason), do: "screen_environment_unavailable"

  defp drop_consent(%{} = inner), do: Map.delete(inner, "consent")
  defp drop_consent(other), do: other

  # Only a start names a device to lease; the station asks consent of a phone alone.
  defp put_android_consent(payload, "start", target, ctx) do
    device = payload["target"] || get_in(payload, ["args", "target"])

    if is_binary(device) and
         consented?(ctx, @android_consent_capability, target.device_id, device),
       do: Map.put(payload, "consent", true),
       else: payload
  end

  defp put_android_consent(payload, _action, _target, _ctx), do: payload

  # The newest requests of this Conversation (at most a listing's 100): a consent
  # older than those is asked again.
  defp consented?(ctx, capability, device_id, device) do
    with %{"surface_ref" => %{"conversation_id" => conversation}} <-
           SalixAgent.Tools.OAuth.conversation_surface(ctx),
         {:ok, %{tenant: tenant, group_id: group_id}} <-
           OAuthStore.agent_oauth_context(ctx.agent_id),
         {:ok, requests} <-
           SalixAgent.CapabilityRequests.list_conversation(group_id, tenant, conversation) do
      Enum.any?(requests, fn request ->
        consent = get_in(request, ["request_payload", "computer_use_start"]) || %{}

        request["request_type"] == "computer_use_start" and request["status"] == "completed" and
          get_in(request, ["response_payload", "approved"]) == true and
          consent["capability"] == capability and
          consent["device_id"] == device_id and consent["target"] == device
      end)
    else
      _ -> false
    end
  end

  # The phone's owner allows this Conversation on its card; the call stays open
  # until they decide or the card expires. Approved, the Agent starts again.
  defp await_android_consent(response, target, ctx) do
    await_consent(response, target, ctx, %{
      capability: @android_consent_capability,
      tool: "env.android",
      wait: "phone consent",
      unavailable:
        "android_consent_unavailable: a phone is used only from a Comma conversation, where its owner allows it",
      instructions:
        "This is a person's phone. The Comma app shows its owner a card in this conversation to allow it. " <>
          "This call returns approved or denied; once approved, call env.android start again."
    })
  end

  defp await_consent(response, target, ctx, kind) do
    surface = SalixAgent.Tools.OAuth.conversation_surface(ctx) || raise kind.unavailable

    {:ok, %{tenant: tenant, group_id: group_id}} = OAuthStore.agent_oauth_context(ctx.agent_id)
    session_id = ctx.session_id
    tool_call_id = ctx[:tool_call_id] || random_hex()

    {:ok, request} =
      SalixAgent.CapabilityRequestStore.create_capability_request(
        Map.merge(surface, %{
          "tenant_id" => tenant,
          "group_id" => group_id,
          "source_agent_id" => ctx.agent_id,
          "source_session_id" => session_id,
          "tool_call_id" => tool_call_id,
          "request_type" => "computer_use_start",
          "request_payload" => %{
            "computer_use_start" => %{
              "capability" => kind.capability,
              "tool_name" => kind.tool,
              "device_id" => target.device_id,
              "environment_id" => target.environment_id,
              "target" => response["target"],
              "title" => response["title"]
            }
          },
          "expires_at" => SystemsClock.system_time(:second) + @android_consent_ttl_seconds
        })
      )

    content =
      Jason.encode!(%{
        "status" => "consent_required",
        "tool_call_id" => tool_call_id,
        "request_id" => request["request_id"],
        "instructions" => kind.instructions
      })

    auto_wait = SalixAgent.Tools.AsyncPolicy.user_interaction_tool_auto_wait_seconds()

    wait =
      SalixAgent.Waits.build(kind.wait, auto_wait, "auto_wait", %{
        "tool_call_id" => tool_call_id,
        "tool_name" => kind.tool
      })

    {content,
     [
       %{
         "type" => "async_tool_call_started",
         "session_id" => session_id,
         "tool_call_id" => tool_call_id,
         "tool_name" => kind.tool,
         "input" => "{}",
         "status" => "running",
         "completion_mode" => "external_callback",
         "started_at" => SystemsClock.system_time(:millisecond),
         "auto_wait_seconds" => auto_wait
       }
       |> Map.merge(SalixAgent.CapabilityRequestStore.execution_fields(request)),
       SalixAgent.Waits.event(session_id, wait)
     ]}
  end

  # A device's screenshot, as env.computer_use gives one: a temporary device
  # reference beside the rest of the observation.
  defp android_image_result(response, target, ctx) do
    rest =
      Map.drop(
        response,
        ~w(image_path image_content_type image_size_bytes image_width image_height image_data)
      )

    text = Jason.encode!(%{"result" => rest})

    if SalixAgent.MediaResolver.supports_images?(ctx.agent_id, ctx) do
      image = %{
        "type" => "image",
        "file_ref" => %{
          "device_id" => target.device_id,
          "environment_id" => target.environment_id,
          "path" => response["image_path"]
        },
        "mime_type" => response["image_content_type"],
        "size_bytes" => response["image_size_bytes"],
        "width" => response["image_width"],
        "height" => response["image_height"]
      }

      Jason.encode!([%{"type" => "text", "text" => text}, image])
    else
      text
    end
  end

  defp random_hex, do: SystemsRuntime.Proc.random_bytes(8) |> Base.encode16(case: :lower)

  defp android_error(response) do
    code = response["error_code"] || "android_action_failed"
    message = response["error"] || "Android action failed"
    "#{code}: #{message}"
  end

  defp android_dispatch_error(reason)
       when reason in [
              :android_not_authorized,
              :android_policy_unavailable,
              :android_plugin_disabled,
              :android_environment_unavailable,
              :android_capability_missing,
              :android_profile_required,
              :android_profile_not_allowed,
              :android_profile_unavailable,
              :android_mode_not_allowed,
              :android_target_required
            ],
       do: Atom.to_string(reason)

  defp android_dispatch_error(:no_environment), do: "android_environment_unavailable"
  defp android_dispatch_error(:timeout), do: "android_transport_ambiguous: timeout"
  defp android_dispatch_error(:disconnected), do: "android_transport_ambiguous: disconnected"
  defp android_dispatch_error(_reason), do: "android_environment_unavailable"

  defp computer_use_mode_overview do
    String.trim("""
    env.computer_use (background mode)

    Background mode drives one native desktop app window through its accessibility tree.
    Never use env.computer_use for websites, web browsers, or Comma itself — use direct
    APIs, the cloud browser (`browser.*`), or Comma's in-app browser via `env.exec`
    (`comma run` / `comma call in-app-browser`).
    On macOS, default chat sessions run silently in the background without stealing focus
    or hijacking the user's cursor; phone and Quick CUA calls act on the physical screen.
    - get_app_state names one app, automatically starts a background session if
      none is active, and returns the authoritative help (on auto-start), a
      snapshot_id, the window's accessibility tree, and its initial screenshot.
      Actions address elements by snapshot_id + element_index (or batch up to
      20 steps via action="actions"), and each returns a fresh snapshot_id plus
      compact <app_state_diff> (screenshots on element actions are opt-in via
      args.screenshot=true, auto-captured for coordinate actions or sparse/canvas
      trees).

    Workflow
    1. With a known device_id, omit environment to use the device's one environment
       with capabilities.computer_use_tool=true; reuse a known environment id. Use
       device.list / device.get only for an unknown device or one with several.
    2. Call env.computer_use(device_id=..., environment=..., action="get_app_state",
       args={app: "<name or bundle id>"}) directly. When no session is active, it
       auto-starts background mode and returns authoritative help alongside the
       snapshot_id, accessibility tree, and screenshot; follow that help verbatim.
       Always pass the app the user requested. Do not act on the previous
       window just because it was active. For physical-screen phone or Quick CUA
       sessions (virtual_desktop: false), follow the connector's help for window focus.
       Call action="start" explicitly only if you need to pre-launch multiple apps
       (args.apps) or set a custom args.title.
       Do NOT activate or bring target apps to the foreground via env.exec (never run
       `open -a` or AppleScript `activate`, which pulls windows onto the user's screen).
       Only if a manual shell launch is unavoidable on macOS, use `open -g -a <App>`
       (always with `-g`).
    3. For each step: env.computer_use(device_id=..., environment=..., action=<name>,
       thinking="<short immediate next step>", args={...}). Pass thinking in the
       same tool call as the action so connector UIs can show progress before
       running it. Screenshots return as temporary device images for model input.
    4. Only if an action fails due to missing macOS permissions, call
       action="permissions-status" or action="open-permission-flow" and wait for
       the user to grant access.
    5. env.computer_use(device_id=..., environment=..., action="end") when done to tear
       the session down cleanly.

    The tool schema on this surface is intentionally free-form: don't try to
    infer arg shapes from this overview. Use the help returned from get_app_state
    or start.
    """)
  end

  defp environment_target!(args, environment) do
    %{device_id: required_arg(args, "device_id"), environment_id: environment}
  end

  # A sandbox's own command line (`comma exec`) names itself: `self` is the
  # device of the station the call came through, in its one environment.
  defp exec_target!(args, "self", %{station_device_id: device_id, agent_id: agent_id})
       when is_binary(device_id) do
    if arg(args, "device_id") not in ["", "self"],
      do: raise("environment self takes no other device_id")

    case EnvDispatch.get_device(agent_id, device_id) do
      {:ok, %{"environments" => [%{"environment_id" => environment} | _]}} ->
        %{device_id: device_id, environment_id: environment}

      _ ->
        unavailable!("env.exec")
    end
  end

  defp exec_target!(_args, "self", _ctx),
    do: raise("environment self is for a call from a Task's own sandbox")

  defp exec_target!(args, environment, _ctx), do: environment_target!(args, environment)

  defp copy_target!(args, side) do
    environment = required_arg(args, side <> "_environment")
    device_id = arg(args, side <> "_device_id")

    if environment == "vfs" do
      if device_id != "", do: raise(side <> "_device_id is only valid for a remote environment")
      "vfs"
    else
      %{device_id: required_arg(args, side <> "_device_id"), environment_id: environment}
    end
  end

  # ---- helpers ----

  # Station targets (`device_id` "station:<id>") go to the station gateway with
  # the full tool ctx, which carries the requester the station call needs;
  # every other target keeps the connector seam.
  defp env_dispatch(ctx, target, fun, args) do
    if SalixAgent.Stations.station_id(target) do
      apply(SalixAgent.Stations.Env, fun, [ctx, target | args])
    else
      apply(EnvDispatch, fun, [ctx.agent_id, target | args])
    end
  end

  # willow's ToolUnavailable pattern (internal/tools/tool_unavailable_error.go):
  # the raised message keeps the `tool "X" unavailable (state): reason` shape.
  @spec unavailable!(String.t()) :: no_return()
  defp unavailable!(tool) do
    raise ~s|tool "#{tool}" unavailable (not_installed): no environment connected|
  end

  # The seam says :no_environment both for a device that is not connected and
  # for a target it cannot resolve. Only on that failure is the device read once,
  # so a wrong device id or an environment the device does not have says so
  # instead of reading as an offline machine.
  @spec unavailable!(String.t(), map(), term()) :: no_return()
  defp unavailable!(tool, ctx, %{device_id: device_id, environment_id: environment} = target) do
    lookup =
      if SalixAgent.Stations.station_id(target),
        do: :station,
        else: EnvDispatch.get_device(ctx.agent_id, device_id)

    case lookup do
      {:ok, %{"device_kind" => "stillfail"}} ->
        raise ~s|tool "#{tool}": device #{device_id} is a connected still.fail workspace (Monoid), which runs no command and serves no file. | <>
                SalixAgent.Tools.Stations.stillfail_note()

      {:ok, device} ->
        ids =
          for %{"environment_id" => id} when is_binary(id) <- device["environments"] || [], do: id

        status = trimmed(device["status"])
        label = trimmed(device["name"] || device["alias"])
        label_suffix = if(label, do: " (#{label})", else: "")

        cond do
          ids != [] and environment != "" and environment not in ids ->
            raise ~s|tool "#{tool}": device #{device_id} has no environment "#{environment}"; its environments: #{Enum.join(ids, ", ")}|

          status != nil and status != "connected" and ids == [] ->
            raise ~s|tool "#{tool}": device #{device_id}#{label_suffix} is not connected (status: #{status}) and has no available environments; check its connection or setup before retrying|

          status != nil and status != "connected" ->
            raise ~s|tool "#{tool}": device #{device_id}#{label_suffix} is not connected (status: #{status}); check its connection or wake it before retrying|

          environment in ids ->
            unavailable!(tool)

          ids == [] ->
            raise ~s|tool "#{tool}": device #{device_id} has no environment "#{environment}"; it has no environment connected right now|

          true ->
            raise ~s|tool "#{tool}": device #{device_id} has no environment "#{environment}"; its environments: #{Enum.join(ids, ", ")}|
        end

      {:error, :not_found} ->
        raise ~s|tool "#{tool}": device #{device_id} is not in this workspace; device.list shows its devices|

      _station_or_failed_lookup ->
        unavailable!(tool)
    end
  end

  defp unavailable!(tool, _ctx, _target), do: unavailable!(tool)

  defp present?(v), do: is_binary(v) and String.trim(v) != ""
  defp trimmed(v), do: if(present?(v), do: String.trim(v))

  defp put_optional_nonblank(map, _key, value) when value in [nil, ""], do: map
  defp put_optional_nonblank(map, key, value), do: Map.put(map, key, value)

  defp put_optional(map, _key, nil), do: map
  defp put_optional(map, key, value), do: Map.put(map, key, value)

  defp int_opt(nil), do: nil
  defp int_opt(""), do: nil
  defp int_opt(v) when is_integer(v), do: v

  defp int_opt(v) when is_binary(v) do
    case Integer.parse(String.trim(v)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp int_opt(_), do: nil

  defp bool_opt(nil), do: nil
  defp bool_opt(v) when is_boolean(v), do: v
  defp bool_opt(v) when is_binary(v), do: String.downcase(String.trim(v)) in ["1", "true", "yes"]
  defp bool_opt(_), do: nil

  defp arg(args, key), do: to_string(raw(args, key) || "")
  defp raw(args, key), do: Map.get(args, key, Map.get(args, String.to_atom(key)))

  defp required_arg(args, key) do
    case String.trim(arg(args, key)) do
      "" -> raise("'#{key}' is required")
      value -> value
    end
  end
end
