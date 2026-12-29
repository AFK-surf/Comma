defmodule SalixStore.GroupTriageBotLimit do
  @moduledoc """
  How many batches written only by bots or apps one internal chat may take to
  a model, or to the Router, in a sliding window. The record holds batch ids
  and times only.

  A place is taken before the first model call, in one conditional write, so
  batches that nodes process at once never take more than the limit. A batch
  claimed again keeps the place it has.
  """

  alias SalixStore.{CasRecord, Keys}

  @type chat :: %{group_id: String.t(), connect_id: String.t(), chat_id: String.t()}

  @doc "Takes a place for `batch_id`: `:admitted`, or `:full` with none left."
  @spec take(chat(), String.t(), keyword()) :: {:ok, :admitted | :full} | {:error, term()}
  def take(chat, batch_id, opts) when is_binary(batch_id) do
    now = Keyword.fetch!(opts, :now_ms)
    limit = Keyword.fetch!(opts, :limit)
    window_ms = Keyword.fetch!(opts, :window_ms)

    with {:ok, record} <-
           CasRecord.update(key(chat), fn current ->
             all = taken(current)
             live = Map.reject(all, fn {_id, at} -> now - at >= window_ms end)

             cond do
               Map.has_key?(live, batch_id) -> {:unchanged, current}
               map_size(live) < limit -> %{"taken" => Map.put(live, batch_id, now)}
               map_size(live) == map_size(all) -> {:unchanged, current || %{}}
               true -> %{"taken" => live}
             end
           end) do
      {:ok, if(Map.has_key?(taken(record), batch_id), do: :admitted, else: :full)}
    end
  end

  @doc "Gives back the place of `batch_id`."
  @spec release(chat(), String.t()) :: :ok | {:error, term()}
  def release(chat, batch_id) do
    with {:ok, _record} <-
           CasRecord.update(key(chat), fn current ->
             taken = taken(current)

             if Map.has_key?(taken, batch_id),
               do: %{"taken" => Map.delete(taken, batch_id)},
               else: {:unchanged, current || %{}}
           end),
         do: :ok
  end

  defp taken(record), do: (record || %{})["taken"] || %{}

  defp key(chat),
    do: Keys.ctl_group_triage_bot_limit(chat.group_id, chat.connect_id, chat.chat_id)
end
