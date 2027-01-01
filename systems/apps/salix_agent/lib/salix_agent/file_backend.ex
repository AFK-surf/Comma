defmodule SalixAgent.FileBackend do
  @moduledoc """
  Agent-visible file backend dispatcher.

  Normal paths are agent workspace files. `/.runtime/compaction-recovery.md` is
  a read-only runtime session file. `/.runtime/skills/...` is a skill projection
  mount backed by SkillStore. `/drive/...` is the user's Comma Drive
  (`SalixAgent.DriveMount`), whose writes are applied as the tool runs and
  return no journal event. `/org/...` is the Organization Drive. It commits
  writes to the shared manifest as the tool runs.
  """

  alias SalixAgent.{
    AgentWorkspace,
    DriveMount,
    OrganizationDriveMount,
    RuntimeFiles,
    SkillProjection,
    SkillStore,
    StorageAuthorization
  }

  @type ctx :: %{required(:agent_id) => String.t(), optional(:session_id) => String.t()}

  @doc "Read a file from the agent-visible filesystem."
  @spec read(ctx(), String.t()) ::
          {:ok, binary(), boolean()} | {:error, :not_found} | {:error, term()}
  def read(ctx, path) do
    ctx = normalize_ctx(ctx)

    cond do
      OrganizationDriveMount.matches?(path) ->
        OrganizationDriveMount.read(ctx, path)

      SkillProjection.matches?(path) ->
        case SkillProjection.read(ctx, path) do
          {:ok, body} -> {:ok, body, false}
          other -> other
        end

      RuntimeFiles.matches?(path) ->
        case RuntimeFiles.read(ctx, path) do
          {:ok, body} -> {:ok, body, false}
          other -> other
        end

      DriveMount.matches?(path) ->
        DriveMount.read(ctx, path)

      true ->
        case AgentWorkspace.read(ctx_agent_id(ctx), path) do
          {:ok, body} -> {:ok, body, false}
          other -> other
        end
    end
  end

  @doc "Read the file and return the precondition for an edit."
  def read_for_edit(ctx, path) do
    ctx = normalize_ctx(ctx)

    cond do
      OrganizationDriveMount.matches?(path) ->
        with {:ok, body, etag} <- OrganizationDriveMount.read_for_edit(ctx, path),
             do: {:ok, body, [if_match: etag]}

      SkillProjection.matches?(path) ->
        with {:ok, _skill, _rel_path, entry} <- SkillProjection.resolve_file(ctx, path),
             {:ok, body} <- SkillStore.read_entry(ctx_agent_id(ctx), entry) do
          {:ok, body, [if_match: entry["hash"]]}
        end

      DriveMount.matches?(path) ->
        with {:ok, body, root} <- DriveMount.read_for_edit(ctx, path),
             do: {:ok, body, [if_match: root]}

      true ->
        with {:ok, body, _truncated} <- read(ctx, path), do: {:ok, body, []}
    end
  end

  @doc "Stream a file from the agent-visible filesystem."
  @spec stream(ctx(), String.t()) ::
          {:ok, Enumerable.t(), non_neg_integer()} | {:error, :not_found} | {:error, term()}
  def stream(ctx, path) do
    ctx = normalize_ctx(ctx)

    cond do
      OrganizationDriveMount.matches?(path) ->
        OrganizationDriveMount.stream(ctx, path)

      SkillProjection.matches?(path) ->
        SkillProjection.stream(ctx, path)

      RuntimeFiles.matches?(path) ->
        with {:ok, body} <- RuntimeFiles.read(ctx, path), do: {:ok, [body], byte_size(body)}

      DriveMount.matches?(path) ->
        DriveMount.stream(ctx, path)

      true ->
        AgentWorkspace.stream(ctx_agent_id(ctx), path)
    end
  end

  @doc "Like `stream/2`, preserving `nil` size when Drive does not report `Content-Length`."
  @spec stream_with_optional_size(ctx(), String.t()) ::
          {:ok, Enumerable.t(), non_neg_integer() | nil} | {:error, :not_found} | {:error, term()}
  def stream_with_optional_size(ctx, path) do
    ctx = normalize_ctx(ctx)

    cond do
      OrganizationDriveMount.matches?(path) ->
        OrganizationDriveMount.stream(ctx, path)

      SkillProjection.matches?(path) ->
        SkillProjection.stream(ctx, path)

      RuntimeFiles.matches?(path) ->
        with {:ok, body} <- RuntimeFiles.read(ctx, path), do: {:ok, [body], byte_size(body)}

      DriveMount.matches?(path) ->
        DriveMount.stream_with_optional_size(ctx, path)

      true ->
        AgentWorkspace.stream(ctx_agent_id(ctx), path)
    end
  end

  @doc """
  List visible file paths. An explicit `/org` prefix uses the Organization
  Drive. The Comma Drive contributes only for an explicit `/drive` prefix.
  """
  @spec list(ctx(), String.t()) ::
          [String.t()] | {:partial, [String.t()], String.t()} | {:error, term()}
  def list(ctx, prefix \\ "") do
    ctx = normalize_ctx(ctx)

    cond do
      OrganizationDriveMount.matches?(prefix) ->
        OrganizationDriveMount.list(ctx, prefix)

      DriveMount.matches?(prefix) ->
        DriveMount.list(ctx, prefix)

      true ->
        (RuntimeFiles.file_paths(ctx, prefix) ++
           SkillProjection.file_paths(ctx, prefix) ++
           AgentWorkspace.list(ctx_agent_id(ctx), prefix))
        |> Enum.reject(&OrganizationDriveMount.matches?/1)
        |> Enum.uniq()
        |> Enum.sort()
    end
  end

  @doc "Stat a visible file path."
  @spec stat(ctx(), String.t()) :: {:ok, map()} | {:error, :not_found} | {:error, term()}
  def stat(ctx, path) do
    ctx = normalize_ctx(ctx)

    cond do
      OrganizationDriveMount.matches?(path) ->
        OrganizationDriveMount.stat(ctx, path)

      SkillProjection.matches?(path) ->
        SkillProjection.stat(ctx, path)

      RuntimeFiles.matches?(path) ->
        RuntimeFiles.stat(ctx, path)

      DriveMount.matches?(path) ->
        DriveMount.stat(ctx, path)

      true ->
        AgentWorkspace.stat(ctx_agent_id(ctx), path)
    end
  end

  @doc "Prepare a write event for the correct backend."
  @spec prepare_write(ctx(), String.t(), binary(), keyword()) ::
          {:ok, map() | nil} | {:error, term()}
  def prepare_write(ctx, path, content, opts \\ []) when is_binary(content) do
    ctx = normalize_ctx(ctx)

    cond do
      OrganizationDriveMount.matches?(path) ->
        OrganizationDriveMount.prepare_write(ctx, path, content, opts)

      SkillProjection.matches?(path) ->
        with :ok <- authorize_skill_write(ctx, path, "skill_file_write"),
             {:ok, skill, rel_path, _entry} <- SkillProjection.resolve_file(ctx, path) do
          SkillStore.prepare_file_write(ctx, skill, rel_path, content, opts)
        end

      DriveMount.matches?(path) ->
        DriveMount.prepare_write(ctx, path, content, opts)

      opts != [] ->
        {:error, :unsupported_write_precondition}

      RuntimeFiles.matches?(path) ->
        {:error, "#{RuntimeFiles.prefix()} is read-only"}

      true ->
        StorageAuthorization.prepare_write(ctx_agent_id(ctx), path, content, ctx)
    end
  end

  @doc "Prepare a streaming write event for the correct backend."
  @spec prepare_write_stream(ctx(), String.t(), Enumerable.t(), keyword()) ::
          {:ok, map() | nil} | {:error, term()}
  def prepare_write_stream(ctx, path, stream, opts \\ []) do
    ctx = normalize_ctx(ctx)

    cond do
      OrganizationDriveMount.matches?(path) ->
        OrganizationDriveMount.prepare_write_stream(ctx, path, stream, opts)

      SkillProjection.matches?(path) ->
        with :ok <- authorize_skill_write(ctx, path, "skill_file_write"),
             {:ok, skill, rel_path, _entry} <- SkillProjection.resolve_file(ctx, path) do
          SkillStore.prepare_file_write_stream(ctx, skill, rel_path, stream)
        end

      RuntimeFiles.matches?(path) ->
        {:error, "#{RuntimeFiles.prefix()} is read-only"}

      DriveMount.matches?(path) ->
        DriveMount.prepare_write_stream(ctx, path, stream, opts)

      true ->
        StorageAuthorization.prepare_write_stream(ctx_agent_id(ctx), path, stream, ctx, opts)
    end
  end

  @doc "Prepare a delete event for the correct backend."
  @spec prepare_delete(ctx(), String.t()) :: {:ok, map()} | {:error, term()}
  def prepare_delete(ctx, path) do
    ctx = normalize_ctx(ctx)

    cond do
      OrganizationDriveMount.matches?(path) ->
        OrganizationDriveMount.prepare_delete(ctx, path)

      SkillProjection.matches?(path) ->
        with :ok <- authorize_skill_write(ctx, path, "skill_file_delete"),
             {:ok, skill, rel_path, _entry} <- SkillProjection.resolve_file(ctx, path) do
          SkillStore.prepare_file_delete(ctx, skill, rel_path)
        end

      RuntimeFiles.matches?(path) ->
        {:error, "#{RuntimeFiles.prefix()} is read-only"}

      DriveMount.matches?(path) ->
        DriveMount.prepare_delete(ctx, path)

      true ->
        {:ok, AgentWorkspace.prepare_delete(path)}
    end
  end

  @doc "Prepare events for copying one visible path to another."
  @spec prepare_copy(ctx(), String.t(), String.t()) ::
          {:ok, [map()], non_neg_integer() | nil} | {:error, term()}
  def prepare_copy(ctx, from, to) do
    ctx = normalize_ctx(ctx)

    cond do
      normal_path?(from) and normal_path?(to) ->
        with {:ok, meta} <- AgentWorkspace.stat(ctx_agent_id(ctx), from) do
          {:ok, [AgentWorkspace.prepare_copy(from, to)], meta[:size] || meta["size"] || 0}
        end

      true ->
        with {:ok, stream, size} <- stream(ctx, from),
             {:ok, event} <- prepare_write_stream(ctx, to, stream) do
          {:ok, journal(event), (event && event["size"]) || size}
        end
    end
  end

  @doc """
  Prepare events for moving one visible path to another. The copy is
  prepared before the delete, so a destination the Drive refuses leaves the
  source in place.
  """
  @spec prepare_move(ctx(), String.t(), String.t()) ::
          {:ok, [map()], non_neg_integer() | nil}
          | {:ok, [map()], non_neg_integer() | nil, {:still_published, String.t(), boolean()}}
          | {:error, term()}
  def prepare_move(ctx, from, to) do
    ctx = normalize_ctx(ctx)

    cond do
      OrganizationDriveMount.matches?(from) or OrganizationDriveMount.matches?(to) ->
        {:error, :organization_drive_move_unsupported}

      same_move_path?(from, to) ->
        with {:ok, meta} <- stat(ctx, from) do
          if (meta[:kind] || meta["kind"]) == "dir" do
            {:error, "#{from} is a directory"}
          else
            {:ok, [], meta[:size] || meta["size"] || 0}
          end
        end

      true ->
        with :ok <- maybe_check_drive_movable(ctx, from),
             {:ok, copy_events, size} <- prepare_copy(ctx, from, to),
             {:ok, delete_event} <- prepare_delete(ctx, from) do
          case delete_event do
            {:still_published, withdrawn} ->
              {:ok, copy_events, size, {:still_published, from, withdrawn}}

            event ->
              {:ok, copy_events ++ journal(event), size}
          end
        end
    end
  end

  defp same_move_path?(from, to) when is_binary(from) and is_binary(to) do
    cond do
      DriveMount.matches?(from) and DriveMount.matches?(to) ->
        DriveMount.relative(from) == DriveMount.relative(to)

      normal_path?(from) and normal_path?(to) ->
        from == to

      true ->
        false
    end
  end

  defp same_move_path?(_from, _to), do: false

  defp maybe_check_drive_movable(ctx, from) do
    if DriveMount.matches?(from), do: DriveMount.check_movable(ctx, from), else: :ok
  end

  @doc "True for ordinary workspace paths."
  @spec normal_path?(String.t()) :: boolean()
  def normal_path?(path),
    do:
      not RuntimeFiles.matches?(path) and not SkillProjection.matches?(path) and
        not DriveMount.matches?(path) and not OrganizationDriveMount.matches?(path)

  @doc "True when a read uses the skill projection."
  def skill_path?(path),
    do: not OrganizationDriveMount.matches?(path) and SkillProjection.matches?(path)

  # The Drive mount applies its change as the tool runs and returns no event.
  defp journal(nil), do: []
  defp journal(event), do: [event]

  defp normalize_ctx(ctx) when is_map(ctx) do
    case ctx_agent_id(ctx) do
      agent_id when is_binary(agent_id) and agent_id != "" ->
        ctx

      _ ->
        raise ArgumentError, "FileBackend requires a ctx map with agent_id"
    end
  end

  defp normalize_ctx(_ctx),
    do: raise(ArgumentError, "FileBackend requires a ctx map with agent_id")

  defp ctx_agent_id(ctx), do: Map.get(ctx, :agent_id) || Map.get(ctx, "agent_id")

  defp authorize_skill_write(ctx, path, event_type) do
    StorageAuthorization.authorize_write(%{
      agent_id: ctx_agent_id(ctx),
      events: [%{"type" => event_type, "path" => path}],
      billing_context: Map.get(ctx, :billing_context) || Map.get(ctx, "billing_context") || %{},
      entrypoint: "storage_write",
      actor_type: "tool"
    })
  end
end
