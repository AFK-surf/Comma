defmodule SalixIM.Ports.AgentWorkspace do
  @moduledoc """
  Outbound port used by provider APIs that need to read from or stage files
  into an agent VFS.
  """

  @callback read_upload(agent_id :: String.t(), path :: String.t(), title :: String.t()) ::
              {:ok, %{data: binary(), filename: String.t(), path: String.t()}} | {:error, term()}

  @doc """
  Directory listing for `path`.

  `{:ok, entries}` is a directory (possibly empty, which is how the root of an
  untouched workspace answers), `{:file, entry}` is a path that names a file
  rather than a directory, and `{:error, :not_found}` is neither. That
  three-way answer is why `:not_found` stays an ATOM here while the other
  callbacks flatten errors to a sentence: callers distinguish "no such path"
  from "the VFS is unreachable", and a sentence cannot be matched on.
  `put_ref` additionally preserves typed errors for Conversation delivery,
  whose existing participant owner must classify bounded retries.
  """
  @callback list(agent_id :: String.t(), path :: String.t()) ::
              {:ok, [map()]} | {:file, map()} | {:error, :not_found} | {:error, term()}

  @callback write(agent_id :: String.t(), path :: String.t(), body :: binary()) ::
              {:ok, %{path: String.t(), size: non_neg_integer()}} | {:error, term()}

  @callback write_stream(agent_id :: String.t(), path :: String.t(), stream :: Enumerable.t()) ::
              {:ok, map()} | {:error, term()}

  @doc "The adapter preserves storage/control error terms; the dispatcher owns display formatting."
  @callback put_ref(agent_id :: String.t(), path :: String.t(), ref :: map()) ::
              {:ok, %{path: String.t(), size: non_neg_integer()}} | {:error, term()}

  @callback file_ref(agent_id :: String.t(), path :: String.t()) ::
              {:ok, map()} | {:error, term()}

  @callback delete(agent_id :: String.t(), path :: String.t()) ::
              {:ok, map()} | {:error, term()}

  @callback read_stream(agent_id :: String.t(), path :: String.t()) ::
              {:ok, Enumerable.t(), non_neg_integer(), String.t()} | {:error, term()}

  @callback read_ref_stream(agent_id :: String.t(), ref :: map(), filename :: String.t()) ::
              {:ok, Enumerable.t(), non_neg_integer(), String.t()} | {:error, term()}

  @doc "As `read_ref_stream/3`, `length` bytes from `offset`; the size is still the whole body's."
  @callback read_ref_stream(
              agent_id :: String.t(),
              ref :: map(),
              filename :: String.t(),
              range :: {non_neg_integer(), non_neg_integer()}
            ) ::
              {:ok, Enumerable.t(), non_neg_integer(), String.t()} | {:error, term()}

  @doc "All file entries under `prefix` as `{path, size}` tuples."
  @callback entries(agent_id :: String.t(), prefix :: String.t()) ::
              {:ok, [{String.t(), non_neg_integer()}]} | {:error, term()}

  @optional_callbacks read_ref_stream: 4, entries: 2, delete: 2, write_stream: 3

  @spec read_upload(String.t() | nil, term(), term()) :: {:ok, map()} | {:error, term()}
  def read_upload(agent_id, path, title \\ "") do
    impl().read_upload(to_string(agent_id || ""), to_string(path || ""), to_string(title || ""))
  end

  @spec list(String.t() | nil, term()) ::
          {:ok, [map()]} | {:file, map()} | {:error, :not_found} | {:error, term()}
  def list(agent_id, path) do
    impl().list(to_string(agent_id || ""), to_string(path || ""))
  end

  @spec entries(String.t() | nil, term()) ::
          {:ok, [{String.t(), non_neg_integer()}]} | {:error, term()}
  def entries(agent_id, prefix) do
    mod = impl()

    if function_exported?(mod, :entries, 2) do
      mod.entries(to_string(agent_id || ""), to_string(prefix || ""))
    else
      {:error, :unsupported}
    end
  end

  @spec write(String.t() | nil, term(), binary()) :: {:ok, map()} | {:error, term()}
  def write(agent_id, path, body) when is_binary(body) do
    impl().write(to_string(agent_id || ""), to_string(path || ""), body)
  end

  @spec write_stream(String.t() | nil, term(), Enumerable.t()) :: {:ok, map()} | {:error, term()}
  def write_stream(agent_id, path, stream) do
    mod = impl()

    if function_exported?(mod, :write_stream, 3) do
      mod.write_stream(to_string(agent_id || ""), to_string(path || ""), stream)
    else
      {:error, :unsupported}
    end
  end

  @doc """
  Maps an existing blob into the Agent VFS. Provider callers retain the original
  human-readable errors. Conversation attachment materialization and provider
  attachment staging request `preserve_error: true` so they can classify
  failures; this option does not change the write, authorization, or retry owner.
  """
  @spec put_ref(String.t() | nil, term(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def put_ref(agent_id, path, ref, opts \\ []) do
    result = impl().put_ref(to_string(agent_id || ""), to_string(path || ""), ref)

    case result do
      {:error, reason} ->
        {:error,
         if(Keyword.get(opts, :preserve_error, false), do: reason, else: display_error(reason))}

      other ->
        other
    end
  end

  defp display_error(reason) when is_binary(reason), do: reason
  defp display_error({:bad_request, message}) when is_binary(message), do: message
  defp display_error(reason), do: inspect(reason)

  @spec file_ref(String.t() | nil, term()) :: {:ok, map()} | {:error, term()}
  def file_ref(agent_id, path) do
    impl().file_ref(to_string(agent_id || ""), to_string(path || ""))
  end

  @spec delete(String.t() | nil, term()) :: {:ok, map()} | {:error, term()}
  def delete(agent_id, path) do
    mod = impl()

    if function_exported?(mod, :delete, 2) do
      mod.delete(to_string(agent_id || ""), to_string(path || ""))
    else
      {:ok, %{"deleted" => 0}}
    end
  end

  @spec read_stream(String.t() | nil, term()) ::
          {:ok, Enumerable.t(), non_neg_integer(), String.t()} | {:error, term()}
  def read_stream(agent_id, path) do
    impl().read_stream(to_string(agent_id || ""), to_string(path || ""))
  end

  @spec read_ref_stream(String.t() | nil, map(), term()) ::
          {:ok, Enumerable.t(), non_neg_integer(), String.t()} | {:error, term()}
  def read_ref_stream(agent_id, ref, filename) when is_map(ref) do
    impl().read_ref_stream(
      to_string(agent_id || ""),
      ref,
      to_string(filename || "")
    )
  end

  @spec read_ref_stream(String.t() | nil, map(), term(), {non_neg_integer(), non_neg_integer()}) ::
          {:ok, Enumerable.t(), non_neg_integer(), String.t()} | {:error, term()}
  def read_ref_stream(agent_id, ref, filename, {_offset, _length} = range) when is_map(ref) do
    impl().read_ref_stream(
      to_string(agent_id || ""),
      ref,
      to_string(filename || ""),
      range
    )
  end

  defp impl, do: SystemsRuntime.get_env(:salix_im, :agent_workspace_mod, __MODULE__.Unconfigured)

  defmodule Unconfigured do
    @moduledoc false
    @behaviour SalixIM.Ports.AgentWorkspace

    @impl true
    def read_upload(_agent_id, _path, _title), do: {:error, "agent VFS is not available"}

    @impl true
    def list(_agent_id, _path), do: {:error, "agent VFS is not available"}

    @impl true
    def write(_agent_id, _path, _body), do: {:error, "agent VFS is not available"}

    @impl true
    def put_ref(_agent_id, _path, _ref), do: {:error, "agent VFS is not available"}

    @impl true
    def file_ref(_agent_id, _path), do: {:error, "agent VFS is not available"}

    @impl true
    def read_stream(_agent_id, _path), do: {:error, "agent VFS is not available"}

    @impl true
    def read_ref_stream(_agent_id, _ref, _filename),
      do: {:error, "agent VFS is not available"}

    @impl true
    def read_ref_stream(_agent_id, _ref, _filename, _range),
      do: {:error, "agent VFS is not available"}
  end
end
