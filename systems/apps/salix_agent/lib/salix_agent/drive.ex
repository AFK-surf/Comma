defmodule SalixAgent.Drive do
  @moduledoc """
  Port to the user's Comma Drive: the files a Workspace's members sync through
  Synchronicity, reached server-side through its control plane rather than
  through any device of theirs.

  The agent sees it as the `/drive/...` mount of `SalixAgent.FileBackend`
  (`SalixAgent.DriveMount`). Paths handed to an implementation are relative
  to the Drive root, without a leading slash; `""` is the root itself.

  The implementation is bound by `Salix.App`
  (`Application.put_env(:salix_agent, :drive_mod, Salix.Bindings.AgentDrive)`),
  which resolves an agent's group to its Drive binding; an unbound port
  answers `{:error, :drive_not_configured}` for everything, so the mount
  reads as absent rather than failing the node.

  What a caller may assume of an implementation, and no more:

    * A write lands as the hosted replica's own version of the path and never
      alters a version the user's device published; both stay visible. The
      user's devices see it at their next sync, not instantly.
    * A delete withdraws the hosted replica's version only. `still_published:
      true` means a user's device still asserts the path, which is not a
      failure and must not be retried.
    * Reads serve the newest version a user's device or the hosted replica
      holds, so a read sees every acknowledged write. With the devices offline,
      a file the user just saved on one may not be there yet.
  """

  alias SalixAgent.OAuthStore

  @type ctx :: %{required(:agent_id) => String.t(), optional(atom() | String.t()) => term()}

  @typedoc "One entry of a Drive directory."
  @type entry :: %{
          path: String.t(),
          name: String.t(),
          kind: String.t(),
          size: non_neg_integer(),
          modified_at: non_neg_integer() | nil
        }

  @type write_result :: %{size: non_neg_integer(), root: String.t() | nil}
  @type delete_result :: %{withdrawn: boolean(), still_published: boolean()}
  @type status :: %{available: boolean(), writable: boolean(), detail: String.t()}

  @doc "The entries of one directory (`\"\"` for the root)."
  @callback list(group_id :: String.t(), path :: String.t()) ::
              {:ok, [entry()]} | {:error, term()}

  @doc "The entries of one directory with walk options (e.g. cached `hosted_reader`)."
  @callback list(group_id :: String.t(), path :: String.t(), opts :: keyword()) ::
              {:ok, [entry()]} | {:error, term()}

  @doc "Optional walk-level list options resolved once before traversing a directory tree."
  @callback list_opts(group_id :: String.t()) :: keyword()

  @doc "Optional check for whether any directory listing in a walk was truncated at its page cap."
  @callback walk_truncated?(opts :: keyword()) :: boolean()

  @doc "Metadata of one path, file or directory."
  @callback stat(group_id :: String.t(), path :: String.t()) ::
              {:ok, entry()} | {:error, :not_found | term()}

  @doc "Metadata of one path with walk/probe options (e.g. `skip_dir_probe: true`, `deadline_ms:`)."
  @callback stat(group_id :: String.t(), path :: String.t(), opts :: keyword()) ::
              {:ok, entry()} | {:error, :not_found | term()}

  @doc "At most `max_bytes` of one file; the flag says whether it was longer."
  @callback read(group_id :: String.t(), path :: String.t(), max_bytes :: pos_integer()) ::
              {:ok, binary(), boolean()} | {:error, :not_found | term()}

  @doc "Reads a file along with the selected version's `root` for `If-Match` edits."
  @callback read_for_edit(group_id :: String.t(), path :: String.t(), max_bytes :: pos_integer()) ::
              {:ok, binary(), boolean(), String.t() | nil} | {:error, :not_found | term()}

  @doc "Checks whether `path` can be moved off the cloud mount (no user device publishes any live version)."
  @callback check_movable(group_id :: String.t(), path :: String.t()) ::
              :ok | {:error, :device_published | :not_found | term()}

  @doc "A lazy stream of one file's bytes, consumed by the calling process."
  @callback stream(group_id :: String.t(), path :: String.t()) ::
              {:ok, Enumerable.t(), non_neg_integer() | nil} | {:error, :not_found | term()}

  @doc "Publishes `body` (a binary, or an enumerable totalling `size` bytes)."
  @callback write(
              group_id :: String.t(),
              path :: String.t(),
              body :: iodata() | Enumerable.t(),
              size :: non_neg_integer()
            ) :: {:ok, write_result()} | {:error, term()}

  @doc "Publishes `body` with options (e.g. `if_none_match: true`, `if_match: root`)."
  @callback write(
              group_id :: String.t(),
              path :: String.t(),
              body :: iodata() | Enumerable.t(),
              size :: non_neg_integer(),
              opts :: keyword()
            ) :: {:ok, write_result()} | {:error, term()}

  @optional_callbacks write: 5,
                      list: 3,
                      list_opts: 1,
                      walk_truncated?: 1,
                      stat: 3,
                      read_for_edit: 3,
                      check_movable: 2

  @callback delete(group_id :: String.t(), path :: String.t()) ::
              {:ok, delete_result()} | {:error, term()}

  @doc "Whether the Drive can serve reads and take writes for this group now."
  @callback status(group_id :: String.t()) :: {:ok, status()} | {:error, term()}

  @doc "The bound implementation."
  @spec impl() :: module()
  def impl, do: SystemsRuntime.get_env(:salix_agent, :drive_mod, __MODULE__.Unconfigured)

  @doc "True when a product has bound a Drive implementation."
  @spec configured?() :: boolean()
  def configured?, do: impl() != __MODULE__.Unconfigured

  @spec list(ctx(), String.t(), keyword()) :: {:ok, [entry()]} | {:error, term()}
  def list(ctx, path, opts \\ [])

  def list(ctx, path, []) do
    filter_tombstones(call(ctx, :list, [path]))
  end

  def list(ctx, path, opts) when is_list(opts) do
    mod = impl()

    result =
      if Code.ensure_loaded?(mod) and function_exported?(mod, :list, 3),
        do: call(ctx, :list, [path, opts]),
        else: call(ctx, :list, [path])

    filter_tombstones(result)
  end

  defp filter_tombstones({:ok, entries}) when is_list(entries) do
    {:ok, Enum.reject(entries, &tombstone_entry?/1)}
  end

  defp filter_tombstones(other), do: other

  defp tombstone_entry?(%{kind: "tombstone"}), do: true
  defp tombstone_entry?(%{"kind" => "tombstone"}), do: true
  defp tombstone_entry?(_), do: false

  @spec list_opts(ctx()) :: keyword()
  def list_opts(ctx) do
    mod = impl()

    if Code.ensure_loaded?(mod) and function_exported?(mod, :list_opts, 1) do
      case call(ctx, :list_opts, []) do
        opts when is_list(opts) -> opts
        _ -> []
      end
    else
      []
    end
  end

  @spec walk_truncated?(keyword()) :: boolean()
  def walk_truncated?(opts) when is_list(opts) do
    mod = impl()

    opts != [] and Code.ensure_loaded?(mod) and function_exported?(mod, :walk_truncated?, 1) and
      mod.walk_truncated?(opts) == true
  end

  @spec stat(ctx(), String.t(), keyword()) :: {:ok, entry()} | {:error, term()}
  def stat(ctx, path, opts \\ [])

  def stat(ctx, path, []) do
    hide_tombstone_stat(call(ctx, :stat, [path]))
  end

  def stat(ctx, path, opts) when is_list(opts) do
    mod = impl()

    result =
      if Code.ensure_loaded?(mod) and function_exported?(mod, :stat, 3),
        do: call(ctx, :stat, [path, opts]),
        else: call(ctx, :stat, [path])

    hide_tombstone_stat(result)
  end

  defp hide_tombstone_stat({:ok, entry}) do
    if tombstone_entry?(entry), do: {:error, :not_found}, else: {:ok, entry}
  end

  defp hide_tombstone_stat(other), do: other

  @spec read(ctx(), String.t(), pos_integer()) :: {:ok, binary(), boolean()} | {:error, term()}
  def read(ctx, path, max_bytes), do: call(ctx, :read, [path, max_bytes])

  @spec read_for_edit(ctx(), String.t(), pos_integer()) ::
          {:ok, binary(), boolean(), String.t() | nil} | {:error, term()}
  def read_for_edit(ctx, path, max_bytes) do
    mod = impl()

    if Code.ensure_loaded?(mod) and function_exported?(mod, :read_for_edit, 3) do
      call(ctx, :read_for_edit, [path, max_bytes])
    else
      before_root = stat_root(ctx, path)

      with {:ok, body, truncated} <- read(ctx, path, max_bytes) do
        after_root = stat_root(ctx, path)

        root =
          if is_binary(before_root) and before_root != "" and before_root == after_root,
            do: before_root,
            else: nil

        {:ok, body, truncated, root}
      end
    end
  end

  defp stat_root(ctx, path) do
    case stat(ctx, path) do
      {:ok, %{root: r}} when is_binary(r) and r != "" -> r
      _ -> nil
    end
  end

  @spec check_movable(ctx(), String.t()) :: :ok | {:error, term()}
  def check_movable(ctx, path) do
    mod = impl()

    if Code.ensure_loaded?(mod) and function_exported?(mod, :check_movable, 2) do
      call(ctx, :check_movable, [path])
    else
      :ok
    end
  end

  @spec stream(ctx(), String.t()) ::
          {:ok, Enumerable.t(), non_neg_integer() | nil} | {:error, term()}
  def stream(ctx, path), do: call(ctx, :stream, [path])

  @spec write(ctx(), String.t(), iodata() | Enumerable.t(), non_neg_integer(), keyword()) ::
          {:ok, write_result()} | {:error, term()}
  def write(ctx, path, body, size, opts \\ [])

  def write(ctx, path, body, size, []), do: call(ctx, :write, [path, body, size])

  def write(ctx, path, body, size, opts) when is_list(opts) do
    mod = impl()

    cond do
      Code.ensure_loaded?(mod) and function_exported?(mod, :write, 5) ->
        call(ctx, :write, [path, body, size, opts])

      Keyword.get(opts, :if_none_match) == true or is_binary(Keyword.get(opts, :if_match)) ->
        {:error, :unsupported}

      true ->
        call(ctx, :write, [path, body, size])
    end
  end

  @spec delete(ctx(), String.t()) :: {:ok, delete_result()} | {:error, term()}
  def delete(ctx, path), do: call(ctx, :delete, [path])

  @spec status(ctx()) :: {:ok, status()} | {:error, term()}
  def status(ctx), do: call(ctx, :status, [])

  # The group the Drive belongs to: the ctx's own when the runtime put it
  # there, else the agent's record, the way group-scoped runtimes resolve it.
  defp call(ctx, command, args) do
    with {:ok, group_id} <- group_id(ctx) do
      apply(impl(), command, [group_id | args])
    end
  end

  defp group_id(ctx) when is_map(ctx) do
    case Map.get(ctx, :group_id) || Map.get(ctx, "group_id") do
      group_id when is_binary(group_id) and group_id != "" ->
        {:ok, group_id}

      _ ->
        agent_id = Map.get(ctx, :agent_id) || Map.get(ctx, "agent_id")

        with {:ok, context} when is_map(context) <- OAuthStore.agent_oauth_context(agent_id),
             group_id when is_binary(group_id) and group_id != "" <-
               context[:group_id] || context["group_id"] do
          {:ok, group_id}
        else
          {:error, _} = error -> error
          _ -> {:error, :missing_group_id}
        end
    end
  end

  defmodule Unconfigured do
    @moduledoc "The port with no product behind it: every call is refused."
    @behaviour SalixAgent.Drive

    @impl true
    def list(_group_id, _path), do: {:error, :drive_not_configured}
    @impl true
    def stat(_group_id, _path), do: {:error, :drive_not_configured}
    @impl true
    def read(_group_id, _path, _max_bytes), do: {:error, :drive_not_configured}
    @impl true
    def stream(_group_id, _path), do: {:error, :drive_not_configured}
    @impl true
    def write(_group_id, _path, _body, _size), do: {:error, :drive_not_configured}
    @impl true
    def delete(_group_id, _path), do: {:error, :drive_not_configured}
    @impl true
    def status(_group_id), do: {:error, :drive_not_configured}
  end
end
