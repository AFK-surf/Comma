defmodule SalixIM.LarkThreads do
  @moduledoc """
  The Lark threads a connect's bot answers in.

  A group message reaches the Router when it mentions the bot. A reply of the
  bot opens a thread under that message, and people then go on in the thread
  without another mention. `join/3` marks a thread when the bot sends into it;
  `joined?/3` is what `SalixIM.LarkInbound` asks about a group message of a
  thread that does not mention the bot.

  A mark lasts 30 days from the last write (`join/3`), and read hits never renew
  it, so a thread people left stops reaching the Router. The mark is a fact
  about one connect, chat and thread; it is no grant: a message admitted by it
  never runs a control command (`SalixIM.LarkInbound`).
  """

  alias SalixStore.{CasRecord, Keys}

  @ttl_ms 30 * 24 * 60 * 60 * 1_000

  @doc "Marks a thread the bot sent into. Best effort for the caller: the send already happened."
  @spec join(map(), term(), term()) :: :ok | {:error, term()}
  def join(connect, chat_id, thread_id) when is_map(connect) do
    with {:ok, key} <- key(connect, chat_id, thread_id) do
      mark = %{"expires_at" => SystemsClock.system_time(:millisecond) + @ttl_ms}

      case CasRecord.create(key, mark) do
        {:ok, _record} -> :ok
        {:error, :exists} -> extend(key)
        {:error, _reason} = error -> error
      end
    end
  end

  @doc "Marks a derived thread unless already `:left`; does not renew active marks."
  @spec join_if_not_left(map(), term(), term()) :: :ok | {:error, :thread_left | term()}
  def join_if_not_left(connect, chat_id, thread_id) when is_map(connect) do
    if SalixIM.LarkSuiteInboundGate.privacy_connect?(connect) do
      :ok
    else
      with {:ok, key} <- key(connect, chat_id, thread_id) do
        now = SystemsClock.system_time(:millisecond)

        update_result(key, fn
          nil -> %{"expires_at" => now + @ttl_ms}
          %{"expires_at" => exp} = cur when is_integer(exp) and exp > now -> {:unchanged, cur}
          %{"left_at" => left_at} when not is_nil(left_at) -> {:error, :thread_left}
          cur -> cur |> Map.put("expires_at", now + @ttl_ms) |> Map.delete("left_at")
        end)
      end
    end
  end

  @doc "True for a thread the bot sent into and people still use, without extending the mark."
  @spec joined?(map(), term(), term()) :: boolean()
  def joined?(connect, chat_id, thread_id) when is_map(connect),
    do: status(connect, chat_id, thread_id) == :joined

  @doc "Returns `:joined`, `:left`, or `:none` without extending the mark."
  @spec status(map(), term(), term()) :: :joined | :left | :none
  def status(connect, chat_id, thread_id) when is_map(connect) do
    with {:ok, key} <- key(connect, chat_id, thread_id),
         {:ok, record} <- CasRecord.get(key) do
      cond do
        is_integer(record["expires_at"]) and
            record["expires_at"] > SystemsClock.system_time(:millisecond) ->
          :joined

        not is_nil(record["left_at"]) ->
          :left

        true ->
          :none
      end
    else
      _unknown -> :none
    end
  end

  @doc """
  Stops following a thread on the Router's request: marks it `:left` (creating
  the tombstone when absent, except for an absent `chat_id == thread_id`
  created-group mark), so unmentioned messages and group triage stay quiet. A
  later send of the bot into the thread (`join/3`) follows it again.
  """
  @spec leave(map(), term(), term()) :: :ok | {:error, term()}
  def leave(connect, chat_id, thread_id) when is_map(connect) do
    with {:ok, key} <- key(connect, chat_id, thread_id),
         {:ok, kind} <- SalixIM.LarkSuiteInboundGate.connect_kind(connect) do
      if kind == "privacy" do
        :ok
      else
        same? = String.trim(chat_id) == String.trim(thread_id)
        left_at = SystemsClock.system_time(:millisecond)

        update_result(key, fn
          nil when same? -> {:unchanged, %{}}
          nil -> %{"expires_at" => 0, "left_at" => left_at}
          %{"expires_at" => 0, "left_at" => ex} = cur when not is_nil(ex) -> {:unchanged, cur}
          cur -> cur |> Map.put("expires_at", 0) |> Map.put("left_at", left_at)
        end)
      end
    end
  end

  defp update_result(key, fun) do
    case CasRecord.update(key, fun) do
      {:ok, _record} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp extend(key) do
    expires_at = SystemsClock.system_time(:millisecond) + @ttl_ms

    case CasRecord.update(
           key,
           &(&1 |> Map.put("expires_at", expires_at) |> Map.delete("left_at"))
         ) do
      {:ok, _record} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp key(connect, chat_id, thread_id) do
    ids = [connect["group_id"], connect["connect_id"], chat_id, thread_id]

    if Enum.all?(ids, &(is_binary(&1) and String.trim(&1) != "")) do
      [group_id, connect_id, chat_id, thread_id] = Enum.map(ids, &String.trim/1)
      {:ok, Keys.ctl_im_lark_thread(group_id, connect_id, chat_id, thread_id)}
    else
      {:error, :invalid_lark_thread}
    end
  end
end
