defmodule SalixAgent.MemoryBodies do
  @moduledoc """
  A node-local cache of memory file bodies that `memory.search` reads.

  Each search reads every `/memory/**/*.md` file. Without this cache, each
  search reads every body from object storage again, although most files have
  not changed since the last search.

  A body never changes: `SalixStore.Blob` stores each one write-once under a
  fresh UUID, and a changed file gets a new ref in the workspace manifest. So
  an entry keyed by the blob UUID stays correct for as long as it is kept. A
  caller reaches an entry only through a ref from its own agent's manifest,
  which is the same authority that reads the body from storage.

  Only bodies are kept. A failed read is not kept, and the next search reads
  storage again. The cache holds at most `max_bytes/0`; past that the least
  recently used bodies go first (`SalixAgent.ByteBudgetCache`).
  """

  alias SalixAgent.ByteBudgetCache
  alias SalixStore.Blob

  @table __MODULE__
  @default_max_bytes 64 * 1024 * 1024
  # Per entry, so a key and its bookkeeping count against the budget.
  @entry_overhead 128

  @doc "Creates the cache tables. The application owns them."
  def create_table, do: ByteBudgetCache.create(@table)

  @doc "The byte budget of the cache on this node."
  def max_bytes,
    do: SystemsRuntime.get_env(:salix_agent, :memory_bodies_cache_max_bytes, @default_max_bytes)

  @doc "The body that the manifest `ref` names, from the cache or from storage."
  @spec fetch(String.t(), map()) :: {:ok, binary()} | {:error, term()}
  def fetch(agent_id, %{"kind" => "blob", "uuid" => uuid} = ref) when is_binary(uuid) do
    case ByteBudgetCache.lookup(@table, uuid) do
      {:ok, body} ->
        {:ok, body}

      :miss ->
        with {:ok, body} when is_binary(body) <- Blob.get(agent_id, ref) do
          ByteBudgetCache.put(@table, uuid, body, byte_size(body) + @entry_overhead, max_bytes())
          {:ok, body}
        end
    end
  end

  def fetch(_agent_id, _ref), do: {:error, :invalid_ref}
end
