defmodule SalixAgent.OrganizationDriveMount do
  @moduledoc "The live Organization Drive mounted at `/org`."

  alias SalixAgent.{ExternalChatPolicy, StorageAuthorization}
  alias SalixStore.{Blob, Ids, OrganizationDrive}

  @callback tenant_id(map()) :: {:ok, String.t()} | {:error, term()}

  @prefix "/org"
  @max_path_bytes 1024
  @list_limit 2000

  def matches?(path) when is_binary(path) do
    in_mount?(path) or String.starts_with?(path, [@prefix <> <<0>>, @prefix <> "\\"]) or
      (String.starts_with?(path, "/") and String.valid?(path) and
         in_mount?(Path.expand(path, "/")))
  end

  def matches?(_path), do: false

  defp in_mount?(path), do: path == @prefix or String.starts_with?(path, @prefix <> "/")

  @doc """
  Whether this round reaches `/org`, and whether it may write there
  (`drive.status`). A round whose acting person cannot be told, such as one
  that serves several people at once, reaches nothing here.
  """
  def status(ctx) do
    case authorize(ctx) do
      {:ok, _tenant} ->
        %{
          available: true,
          writable:
            SalixAgent.PrivacyCftPolicy.organization_write?(ctx) and
              SalixAgent.CollaborationPolicy.organization_write?(ctx)
        }

      {:error, _reason} ->
        %{available: false, writable: false}
    end
  rescue
    _error -> %{available: false, writable: false}
  end

  def list(ctx, prefix) do
    prefix =
      if String.ends_with?(prefix, "/"),
        do: binary_part(prefix, 0, byte_size(prefix) - 1),
        else: prefix

    with {:ok, path} <- relative(prefix),
         {:ok, tenant} <- authorize(ctx, prefix) do
      paths = OrganizationDrive.list(tenant, path, @list_limit + 1)

      if length(paths) > @list_limit,
        do: {:error, :organization_drive_list_limit},
        else: Enum.map(paths, &(@prefix <> "/" <> &1))
    end
  end

  def read(ctx, path) do
    with {:ok, body, _etag} <- read_for_edit(ctx, path), do: {:ok, body, false}
  end

  def read_for_edit(ctx, path) do
    with {:ok, tenant, file} <- file(ctx, path),
         {:ok, body} <- Blob.get(tenant, file.blob_ref) do
      {:ok, body, file.etag}
    end
  end

  def stream(ctx, path) do
    with {:ok, tenant, file} <- file(ctx, path), do: Blob.stream(tenant, file.blob_ref)
  end

  def stat(ctx, path) do
    with {:ok, _tenant, file} <- file(ctx, path) do
      {:ok, %{size: file.blob_ref["size"], etag: file.etag, modified_at: file.updated_at}}
    end
  end

  def prepare_write(ctx, path, content, opts) do
    write(ctx, path, opts, &Blob.put(&1, content))
  end

  def prepare_write_stream(ctx, path, stream, opts) do
    write(ctx, path, opts, &Blob.put_stream(&1, stream))
  end

  def prepare_delete(ctx, path) do
    with {:ok, tenant, file} <- file(ctx, path),
         :ok <- authorize_write(ctx, path, "drive_delete"),
         {:ok, ^tenant} <- authorize(ctx),
         :ok <- OrganizationDrive.delete(tenant, file.path, file.etag) do
      {:ok, nil}
    else
      {:ok, _changed_tenant} -> {:error, :forbidden}
      {:error, _reason} = error -> error
    end
  end

  defp write(ctx, path, opts, put_blob) do
    with {:ok, relative_path} <- file_path(path),
         {:ok, tenant} <- authorize(ctx),
         :ok <- authorize_write(ctx, path, "drive_write"),
         existing = OrganizationDrive.get(tenant, relative_path),
         etag = existing && existing.etag,
         :ok <- check_precondition(etag, opts),
         {:ok, ref} <- put_blob.(tenant) do
      case authorize(ctx) do
        {:ok, ^tenant} ->
          case OrganizationDrive.put(tenant, relative_path, etag, ref) do
            :ok -> {:ok, nil}
            {:error, :precondition} = error -> discard(ref, error)
          end

        _denied ->
          discard(ref, {:error, :forbidden})
      end
    end
  end

  defp discard(ref, error) do
    Blob.discard(ref)
    error
  end

  defp check_precondition(etag, opts) do
    cond do
      Keyword.get(opts, :if_none_match) == true and etag != nil -> {:error, :precondition}
      Keyword.has_key?(opts, :if_match) and opts[:if_match] != etag -> {:error, :precondition}
      true -> :ok
    end
  end

  defp file(ctx, path) do
    with {:ok, relative_path} <- file_path(path),
         {:ok, tenant} <- authorize(ctx, path) do
      case OrganizationDrive.get(tenant, relative_path) do
        nil -> {:error, :not_found}
        file -> {:ok, tenant, file}
      end
    end
  end

  defp file_path(path) do
    case relative(path) do
      {:ok, ""} -> {:error, :is_directory}
      result -> result
    end
  end

  defp relative(@prefix), do: {:ok, ""}

  defp relative(@prefix <> "/" <> path) when byte_size(path) <= @max_path_bytes do
    if String.valid?(path) and not String.contains?(path, [<<0>>, "\\"]) and
         Enum.all?(String.split(path, "/"), &(&1 not in ["", ".", ".."])) do
      {:ok, path}
    else
      {:error, :invalid_organization_drive_path}
    end
  end

  defp relative(_), do: {:error, :invalid_organization_drive_path}

  # An Agent of an external chat reaches `/org/external` and nothing else of
  # `/org` (`SalixAgent.ExternalChatPolicy`), one of an unbound chat reaches
  # nothing; neither writes. Of the Collaborative Task Workers, only a
  # Team Collaborative Task's Worker does (`SalixAgent.CollaborationPolicy`).
  defp authorize(ctx, path \\ @prefix) do
    agent_id = ctx[:agent_id] || ctx["agent_id"]

    with true <- chat_read?(ctx, path),
         true <- SalixAgent.CollaborationPolicy.organization_read?(ctx),
         true <- Ids.valid_agent_id?(agent_id),
         group_id = Ids.group_id_from_agent!(agent_id),
         true <- (ctx[:group_id] || ctx["group_id"] || group_id) == group_id,
         module when not is_nil(module) <-
           SystemsRuntime.get_env(:salix_agent, :organization_drive_access),
         {:ok, tenant} when is_binary(tenant) and tenant != "" <-
           module.tenant_id(Map.put(ctx, :group_id, group_id)) do
      {:ok, tenant}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp chat_read?(ctx, path) do
    not ExternalChatPolicy.restricted?(ctx) or
      (ExternalChatPolicy.scope(ctx) != nil and ExternalChatPolicy.readable_path?(path))
  end

  # No privacy Agent and no Collaborative Task Worker writes, edits or deletes
  # in `/org`, whatever the tool.
  defp authorize_write(ctx, path, event_type) do
    if SalixAgent.PrivacyCftPolicy.organization_write?(ctx) and
         not ExternalChatPolicy.restricted?(ctx) and
         SalixAgent.CollaborationPolicy.organization_write?(ctx),
       do: authorize_storage_write(ctx, path, event_type),
       else: {:error, :forbidden}
  end

  defp authorize_storage_write(ctx, path, event_type) do
    StorageAuthorization.authorize_write(%{
      agent_id: ctx[:agent_id] || ctx["agent_id"],
      events: [%{"type" => event_type, "path" => path}],
      billing_context: ctx[:billing_context] || ctx["billing_context"] || %{},
      entrypoint: "storage_write",
      actor_type: "tool"
    })
  end
end
