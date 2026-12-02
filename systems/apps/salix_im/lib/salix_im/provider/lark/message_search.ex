defmodule SalixIM.Provider.Lark.MessageSearch do
  @moduledoc """
  `im_api.lark.search_messages`: keyword search over the record of Lark
  messages.

  It reads the local record (`SalixIM.LarkMessageRecord`), never a Lark search
  API, and is scoped to the caller's connect: its tenant and its app. The
  query grammar is the one `SalixIM.Provider.Slack.SearchQuery` parses; Lark
  ids have the shape its `:feishu` dialect reads.

  Two facts of the record ride on the response: `stale` on a hit that has a
  newer observation the drainer has not moved yet, and `incomplete` when part
  of the searched range is not walked by the history backfill yet.
  """

  alias SalixIM.Provider.LarkSuite.MessageSearch

  @region SalixIM.Provider.LarkSuite.Region.lark()

  @doc """
  Runs one search page. `normalize` turns a reconstructed Lark message object
  into the same agent-facing shape `lark.get_chat_history` returns.
  """
  @spec search(map(), map(), (map() -> map())) :: {:ok, map()} | {:error, String.t()}
  def search(connect, params, normalize),
    do: MessageSearch.search(connect, params, normalize, @region)

  @doc """
  One page of a chat or a thread out of the local index, in the shape of a
  history page, for a read Lark refused. It holds what Lark delivered to the
  bot, thread replies included. `next_page_token` continues it.
  """
  @spec container_page(map(), String.t(), String.t(), map(), (map() -> map())) ::
          {:ok, map()} | {:error, term()}
  def container_page(connect, container_type, container_id, params, normalize),
    do:
      MessageSearch.container_page(
        connect,
        container_type,
        container_id,
        params,
        normalize,
        @region
      )
end
