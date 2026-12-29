defmodule SalixAgent.ImageRefs.ScreenshotCache do
  @moduledoc """
  A node-local cache of the device screenshots that request builds inline.

  Every request of a reply inlines each of the reply's screenshots again
  (`SalixAgent.ImageRefs`). Without this cache each build reads every one of
  them from the device, one after another, and the device deletes a screenshot
  15 minutes after capture. When one expires, the request changes where that
  image was, and the provider's prompt cache misses from there on, on every
  following request of the reply.

  A screenshot's content never changes: the connector names each capture with
  a fresh random name and creates the file exclusively. So an entry stays
  correct for as long as it is kept. Entries are keyed by agent, session,
  device, environment and file name, so a session reads only what it read
  itself.

  Only results that do not change are kept: a prepared image, and the note
  for an expired screenshot. A failure that can pass (an offline device, a
  timeout) is not kept, and the next build asks the device again.

  The table holds at most `max_bytes/0`. Past that, the least recently used
  entries go first, and a build that misses reads the device as it would
  without the cache. There is no timer: a finished reply's screenshots are no
  longer asked for, and newer entries push them out.
  """

  alias SalixAgent.ByteBudgetCache

  @table __MODULE__
  @default_max_bytes 128 * 1024 * 1024
  # Per entry, so a key and its bookkeeping count against the budget.
  @entry_overhead 256

  @doc "Creates the cache tables. The application owns them."
  def create_table, do: ByteBudgetCache.create(@table)

  @doc "The byte budget of the cache on this node."
  def max_bytes,
    do: SystemsRuntime.get_env(:salix_agent, :screenshot_cache_max_bytes, @default_max_bytes)

  @doc """
  The resolved result for `key`, from the cache or from `resolve`.

  `resolve` answers `{:ok, blocks}` or `{:error, reason}`. With no `key` (a
  caller that names no session) nothing is kept.
  """
  def fetch(nil, resolve), do: resolve.()

  def fetch(key, resolve) do
    case ByteBudgetCache.lookup(@table, key) do
      {:ok, result} ->
        result

      :miss ->
        result = resolve.()
        put(key, result)
        result
    end
  end

  @doc "Looks up a cached result for `key` without computing on miss."
  def lookup(nil), do: :miss
  def lookup(key), do: ByteBudgetCache.lookup(@table, key)

  @doc "Stores a cacheable `result` for `key` under the shared byte budget."
  def put(nil, _result), do: :ok

  def put(key, result) do
    if keep?(result) do
      ByteBudgetCache.put(@table, key, result, size(result) + @entry_overhead, max_bytes())
    end

    :ok
  end

  @doc "The cache key of a device screenshot that `ctx` reads, or nil."
  def key(ctx, device_id, environment_id, path) do
    case {ctx_value(ctx, :agent_id), ctx_value(ctx, :session_id)} do
      {agent, session} when is_binary(agent) and is_binary(session) ->
        {agent, session, device_id, environment_id, path}

      _ ->
        nil
    end
  end

  @doc "The cache key of sampled keyframes for a VFS video at `path`, or nil."
  def vfs_video_key(ctx, path, fingerprint) when is_binary(path) and not is_nil(fingerprint) do
    case ctx_value(ctx, :agent_id) do
      agent when is_binary(agent) and agent != "" -> {:vfs_video, agent, path, fingerprint}
      _ -> nil
    end
  end

  def vfs_video_key(_ctx, _path, _fingerprint), do: nil

  defp keep?({:ok, _blocks}), do: true
  defp keep?({:error, :screenshot_expired}), do: true
  defp keep?(_result), do: false

  defp size({:ok, blocks}), do: Enum.reduce(blocks, 0, &(block_size(&1) + &2))
  defp size({:error, _reason}), do: 0

  defp block_size(%{"image_url" => %{"url" => url}}) when is_binary(url), do: byte_size(url)
  defp block_size(%{"text" => text}) when is_binary(text), do: byte_size(text)
  defp block_size(_block), do: 0

  defp ctx_value(ctx, key) when is_map(ctx), do: ctx[key] || ctx[Atom.to_string(key)]
  defp ctx_value(_ctx, _key), do: nil
end
