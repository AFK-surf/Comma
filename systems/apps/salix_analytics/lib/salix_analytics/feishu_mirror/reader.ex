defmodule SalixAnalytics.FeishuMirror.Reader do
  @moduledoc """
  Bounded, tenant- and app-scoped keyword search over the Feishu mirror.

  The adapter owns ClickHouse SQL and decoding only. Authorization, query
  parsing, completeness, stale marks and the agent-facing message shape stay
  in `SalixIM.Provider.Feishu.MessageSearch`.

  Rows are read `FINAL`, so a recall that replaced a message hides it, and
  `deleted = false` is applied after the merge. Every read binds the caller's
  `tenant_id` and `app_id` as the sorting-key prefix; there is no unscoped
  path. Values are bound as ClickHouse query parameters, never interpolated.
  """

  alias SalixAnalytics.LarkSuite.Reader

  @region SalixAnalytics.LarkSuite.Mirror.feishu()

  @doc """
  App-scoped keyword search, newest first by default.

  `patterns` is one AND-group of ILIKE needles, or a list of AND-groups ORed
  together. Positive needles match the normalized text or the raw content
  JSON, so a card whose text projection is thin is still found. Exclusions
  match the normalized text only: NOT-ing the raw JSON would drop every
  message whose envelope happens to contain the word. The cursor is
  `{create_time_us, message_id}`.
  """
  @spec search(map(), keyword()) ::
          {:ok,
           %{
             messages: [map()],
             next_cursor: {non_neg_integer(), String.t()} | nil,
             has_more?: boolean()
           }}
          | {:error, term()}
  def search(scope, opts \\ []), do: Reader.search(scope, opts, @region)

  @doc """
  One keyword search over the group chats of many apps of one tenant, each
  row at or after its app's floor, for the CXO global read
  (`SalixAnalytics.LarkSuite.Reader.search_group_chats/3`).
  """
  @spec search_group_chats(map(), keyword()) ::
          {:ok, %{messages: [map()], next_cursor: nil, has_more?: boolean()}}
          | {:error, term()}
  def search_group_chats(scope, opts \\ []), do: Reader.search_group_chats(scope, opts, @region)

  @doc """
  The current state of named messages in one chat (at most 500), for the
  daily brief. Recalled and unknown messages are absent.
  """
  @spec messages(map(), String.t(), [String.t()]) :: {:ok, [map()]} | {:error, term()}
  def messages(scope, chat_id, message_ids),
    do: Reader.messages(scope, chat_id, message_ids, @region)

  @doc """
  Of `threads` (`{chat_id, root_message_id}`, at most 500), the ones
  `actor_id` wrote in: the root or a reply. No text returns.
  """
  @spec thread_participation(map(), String.t(), [{String.t(), String.t()}]) ::
          {:ok, [{String.t(), String.t()}]} | {:error, term()}
  def thread_participation(scope, actor_id, threads),
    do: Reader.thread_participation(scope, actor_id, threads, @region)

  @doc """
  How many messages each of `actor_ids` (at most 500) wrote in each of
  `chat_ids` (at most 2000) since `after_us`, as `{chat_id, actor_id, count}`.
  Counts only.
  """
  @spec actor_chat_counts(map(), [String.t()], [String.t()], non_neg_integer()) ::
          {:ok, [{String.t(), String.t(), non_neg_integer()}]} | {:error, term()}
  def actor_chat_counts(scope, actor_ids, chat_ids, after_us),
    do: Reader.actor_chat_counts(scope, actor_ids, chat_ids, after_us, @region)
end
