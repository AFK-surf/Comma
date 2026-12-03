defmodule SalixStore.PrivacyCftBindings do
  @moduledoc """
  Storage of the per-chat bindings of a `privacy` Group (`SalixIM.PrivacyCftRouter`).

  A binding is the routing fact of one `(group, connect, chat)`: the chat's own
  Worker (`purpose` `privacy_cft_worker`) and its own Task. It holds no
  message content. `status` is `"provisioning"` until the Worker and Task
  exist, then `"active"`, and `"retiring"` while they are torn down; the record
  is deleted last.

  A Worker scope, keyed by the Worker's `agent_id`, names the one chat that
  Worker may read and answer and whether that chat is external
  (`SalixAgent.PrivacyCftPolicy`). It is written before the Worker's Task
  exists and deleted when the Worker is archived.
  """

  alias SalixStore.{CasRecord, Keys, S3}

  @page_size 100

  @spec key(String.t(), String.t(), String.t()) :: String.t()
  def key(group_id, connect_id, chat_id),
    do: Keys.ctl_privacy_cft_binding(group_id, connect_id, chat_id)

  @doc "The binding of one chat, `:none`, or `{:error, reason}` when it cannot be read."
  @spec get(String.t(), String.t(), String.t()) :: {:ok, map()} | :none | {:error, term()}
  def get(group_id, connect_id, chat_id) do
    case CasRecord.get(key(group_id, connect_id, chat_id)) do
      {:ok, binding} -> {:ok, binding}
      {:error, :not_found} -> :none
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Applies `fun` to the binding of one chat (`nil` when there is none) with a
  conditional write. `fun` answers the new record, `{:unchanged, record}` or
  `{:error, reason}`.
  """
  @spec update(String.t(), String.t(), String.t(), (map() | nil -> term())) ::
          {:ok, map()} | {:error, term()}
  def update(group_id, connect_id, chat_id, fun),
    do: CasRecord.update(key(group_id, connect_id, chat_id), fun)

  @doc "Deletes the binding of one chat. Deleting a missing binding is `:ok`."
  @spec delete(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def delete(group_id, connect_id, chat_id) do
    case S3.delete(key(group_id, connect_id, chat_id)) do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, :not_found} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc """
  One page of a Group's bindings, at most #{@page_size}, after the key
  `opts[:after]` (the `next` a previous page answered, `nil` from the start).
  `next` is the page's last key, or `nil` after the last page. Unreadable
  records are skipped.
  """
  @spec page(String.t(), keyword()) :: {:ok, [map()], String.t() | nil} | {:error, term()}
  def page(group_id, opts \\ []) do
    list_opts =
      [max_keys: @page_size]
      |> then(&if(opts[:after], do: Keyword.put(&1, :start_after, opts[:after]), else: &1))

    with {:ok, %{objects: objects}} <-
           S3.list(Keys.ctl_privacy_cft_bindings_prefix(group_id), list_opts) do
      keys = objects |> Enum.map(& &1.key) |> Enum.take(@page_size)

      bindings =
        for key <- keys,
            {:ok, binding} <- [CasRecord.get(key)],
            do: binding

      {:ok, bindings, if(length(keys) == @page_size, do: List.last(keys))}
    end
  end

  # ---- Worker scopes ----

  @doc "Writes the scope of one privacy Worker."
  @spec put_worker_scope(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def put_worker_scope(agent_id, scope) when is_map(scope),
    do: CasRecord.update(Keys.ctl_privacy_cft_worker(agent_id), fn _current -> scope end)

  @doc "The scope of one privacy Worker, `:none`, or `{:error, reason}`."
  @spec worker_scope(String.t()) :: {:ok, map()} | :none | {:error, term()}
  def worker_scope(agent_id) when is_binary(agent_id) and agent_id != "" do
    case CasRecord.get(Keys.ctl_privacy_cft_worker(agent_id)) do
      {:ok, scope} -> {:ok, scope}
      {:error, :not_found} -> :none
      {:error, _reason} = error -> error
    end
  end

  def worker_scope(_agent_id), do: :none

  @doc "Deletes the scope of one privacy Worker. Deleting a missing scope is `:ok`."
  @spec delete_worker_scope(String.t()) :: :ok | {:error, term()}
  def delete_worker_scope(agent_id) do
    case S3.delete(Keys.ctl_privacy_cft_worker(agent_id)) do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, :not_found} -> :ok
      {:error, _reason} = error -> error
    end
  end
end
