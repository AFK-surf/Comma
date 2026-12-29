defmodule SalixStore.PrivacyCftBindings do
  @moduledoc """
  Storage of the per-chat bindings of a `privacy` Group (`SalixIM.PrivacyCftRouter`).

  A binding is the routing fact of one `(group, connect, chat)`, where each
  forum topic of a Telegram chat is a chat of its own (`place/1`): its own
  Worker (`purpose` `privacy_cft_worker`) and its own Task. It holds no
  message content. `status` is `"provisioning"` until the Worker and Task
  exist, then `"active"`, and `"retiring"` while they are torn down; the record
  is deleted last.

  A Worker scope, keyed by the Worker's `agent_id`, names the one chat that
  Worker may read and answer and whether that chat is external
  (`SalixAgent.PrivacyCftPolicy`). It is written before the Worker's Task
  exists and deleted when the Worker is archived.

  A person of a privacy connect signs in to Feishu or Lark read-only for
  themselves (`privacy_im.sign_in`, `SalixWeb.OAuthFlow.begin_privacy_device/4`).
  Their sign-in is an ordinary OAuth Binding of the Group whose alias and id
  follow from `(connect, open_id)` (`sign_in_alias/3`, `sign_in_binding_id/2`)
  and whose owner is that person. A sign-in begun and not finished is a
  pending record keyed the same way, holding the device code until it is
  confirmed, refused or expires.
  """

  alias SalixStore.{CasRecord, Crypto, Keys, S3}

  @page_size 100

  @spec key(String.t(), String.t(), String.t()) :: String.t()
  def key(group_id, connect_id, chat_id),
    do: Keys.ctl_privacy_cft_binding(group_id, connect_id, chat_id)

  @doc """
  What the functions here take as `chat_id` for a binding, or anything that
  names its chat: the `chat_id`, followed by the Telegram forum topic
  (`message_thread_id`) when it has one.
  """
  @spec place(map()) :: String.t()
  def place(%{"chat_id" => chat_id, "message_thread_id" => topic})
      when is_binary(topic) and topic != "",
      do: chat_id <> "/" <> topic

  def place(%{"chat_id" => chat_id}), do: chat_id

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
    delete_key(Keys.ctl_privacy_cft_worker(agent_id))
  end

  # ---- a person's own read-only sign-in ----

  @doc """
  The alias of the OAuth Binding that holds the read-only Feishu or Lark
  sign-in of the person `open_id` of the privacy connect `connect_id`. It
  follows from the connect and the person, so their sign-in is read with one
  read and never by listing the Group's bindings.
  """
  @spec sign_in_alias(String.t(), String.t(), String.t()) :: String.t()
  def sign_in_alias(provider, connect_id, open_id)
      when provider in ["feishu", "lark"] and is_binary(connect_id) and is_binary(open_id) do
    hash = Crypto.hex(Jason.encode!(["privacy_sign_in", connect_id, open_id]))
    provider <> "-priv-" <> binary_part(hash, 0, 32)
  end

  @doc "The OAuth Binding id of `sign_in_alias/3` (`Salix.Control.OAuthBindings.put_fixed/6`)."
  @spec sign_in_binding_id(String.t(), String.t()) :: String.t()
  def sign_in_binding_id(provider, alias_name) do
    "oauth-" <> binary_part(Crypto.hex(Jason.encode!(["privacy", provider, alias_name])), 0, 32)
  end

  @doc """
  The device-code sign-in the person `open_id` began through `connect_id`
  and has not finished: `{:ok, record}`, `:none`, or `{:error, reason}`.
  """
  @spec pending_sign_in(String.t(), String.t(), String.t()) ::
          {:ok, map()} | :none | {:error, term()}
  def pending_sign_in(group_id, connect_id, open_id) do
    case CasRecord.get(Keys.ctl_privacy_cft_sign_in(group_id, connect_id, open_id)) do
      {:ok, record} -> {:ok, record}
      {:error, :not_found} -> :none
      {:error, _reason} = error -> error
    end
  end

  @doc "Writes the person's pending sign-in, replacing one begun before."
  @spec put_pending_sign_in(String.t(), String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def put_pending_sign_in(group_id, connect_id, open_id, record) when is_map(record),
    do:
      CasRecord.update(
        Keys.ctl_privacy_cft_sign_in(group_id, connect_id, open_id),
        fn _current -> record end
      )

  @doc "Deletes the person's pending sign-in. Deleting a missing one is `:ok`."
  @spec delete_pending_sign_in(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def delete_pending_sign_in(group_id, connect_id, open_id),
    do: delete_key(Keys.ctl_privacy_cft_sign_in(group_id, connect_id, open_id))

  defp delete_key(key) do
    case S3.delete(key) do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, :not_found} -> :ok
      {:error, _reason} = error -> error
    end
  end
end
