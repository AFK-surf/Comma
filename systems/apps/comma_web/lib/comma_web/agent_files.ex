defmodule CommaWeb.AgentFiles do
  @moduledoc """
  The Router VFS files a Comma user sees in Drive (`Comma.SystemFiles`):
  one page of a listing, a read, a replacement and a delete.
  """

  alias CommaWeb.ProactiveNotebook
  alias SalixAgent.AgentWorkspace

  @default_limit 500
  @notebook_path ProactiveNotebook.path()

  @doc "One page of the files under `dir`, in path order."
  def list(scope, dir, opts) do
    agent_id = scope["router_agent_id"]
    limit = Keyword.get(opts, :limit) || @default_limit
    cursor = Keyword.get(opts, :cursor)
    reader = Keyword.get(opts, :reader)

    with {:ok, vfs} <- AgentWorkspace.manifest(agent_id) do
      vfs_entries =
        vfs
        |> Enum.reject(fn {path, _meta} -> path == @notebook_path end)
        |> Enum.filter(fn {path, _meta} ->
          String.starts_with?(path, dir) and (cursor == nil or path > cursor)
        end)

      virtual_entries =
        if String.starts_with?(@notebook_path, dir) and
             (cursor == nil or @notebook_path > cursor) and
             reader == scope["owner_user_id"] do
          case ProactiveNotebook.render_for(scope, reader) do
            {:ok, body} ->
              [
                {@notebook_path,
                 %{
                   "size" => byte_size(body),
                   "hash" => SalixStore.Crypto.hex(body),
                   "modified_at" => SystemsClock.system_time(:second)
                 }}
              ]

            _ ->
              []
          end
        else
          []
        end

      entries =
        (vfs_entries ++ virtual_entries)
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.take(limit + 1)

      {page, rest} = Enum.split(entries, limit)

      {:ok,
       %{
         "files" => for({path, meta} <- page, do: entry_json(path, meta)),
         "next_cursor" => if(rest == [], do: nil, else: page |> List.last() |> elem(0))
       }}
    end
  end

  @doc """
  One file, at most `max_bytes` of it, with the content hash a later write or
  delete names as its precondition.
  """
  def read(scope, @notebook_path, max_bytes, reader) do
    if reader == scope["owner_user_id"] do
      with {:ok, body} <- ProactiveNotebook.render_for(scope, reader),
           true <- byte_size(body) <= max_bytes || {:error, :too_large} do
        {:ok, %{"content" => body, "hash" => SalixStore.Crypto.hex(body)}}
      end
    else
      {:error, :not_found}
    end
  end

  def read(scope, path, max_bytes, _reader) do
    agent_id = scope["router_agent_id"]

    with {:ok, entry} <- AgentWorkspace.entry(agent_id, path),
         true <- (entry["size"] || 0) <= max_bytes || {:error, :too_large},
         {:ok, body} <- SalixStore.Blob.get(agent_id, entry["ref"]),
         true <- byte_size(body) <= max_bytes || {:error, :too_large} do
      {:ok, %{"content" => body, "hash" => entry["hash"]}}
    end
  end

  @doc """
  Creates or replaces one file. With `opts[:expected_hash]`, the file must
  still have that content (an absent file never does): otherwise
  `{:conflict, _}`. The check is not atomic with the commit: a write that
  lands between them can still be overwritten.
  """
  def write(scope, path, body, opts) do
    agent_id = scope["router_agent_id"]

    with {:ok, entry} <- current(agent_id, path),
         :ok <- unchanged(entry, Keyword.get(opts, :expected_hash)),
         {:ok, result} <-
           SalixAgent.Workspace.write(agent_id, path, body,
             idempotency_key: request_key(),
             entrypoint: "drive_system_files",
             actor_type: "user"
           ) do
      # The manifest names a blob by the SHA-256 of its bytes
      # (`SalixStore.Blob`), so this is the hash of exactly what was written.
      {:ok, Map.put(result, "hash", SalixStore.Crypto.hex(body))}
    end
  end

  @doc "Deletes one file, with the same `expected_hash` precondition."
  def delete(scope, path, opts) do
    agent_id = scope["router_agent_id"]

    with {:ok, entry} <- current(agent_id, path),
         true <- entry != nil || {:error, :not_found},
         :ok <- unchanged(entry, Keyword.get(opts, :expected_hash)) do
      SalixAgent.Workspace.delete(agent_id, path,
        idempotency_key: request_key(),
        entrypoint: "drive_system_files",
        actor_type: "user"
      )
    end
  end

  # The manifest entry at `path`, or nil when there is none.
  defp current(agent_id, path) do
    case AgentWorkspace.entry(agent_id, path) do
      {:ok, entry} -> {:ok, entry}
      {:error, :not_found} -> {:ok, nil}
      {:error, _reason} = error -> error
    end
  end

  defp unchanged(_entry, nil), do: :ok
  defp unchanged(%{"hash" => hash}, hash) when is_binary(hash), do: :ok
  defp unchanged(_entry, _expected), do: {:error, {:conflict, "the file changed"}}

  # Each Drive request is its own write: two saves of the same text, or a
  # delete after the file came back, are separate operations, not replays.
  defp request_key, do: Base.url_encode64(SystemsRuntime.Proc.random_bytes(16), padding: false)

  defp entry_json(path, meta) do
    %{
      "path" => path,
      "size" => meta["size"] || 0,
      "hash" => meta["hash"],
      "modified_at" => meta["modified_at"]
    }
  end
end
