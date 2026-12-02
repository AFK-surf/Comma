defmodule SalixIM.Provider.Feishu.MessageSearch do
  @moduledoc """
  `im_api.feishu.search_messages`: keyword search over the Feishu mirror.

  The Feishu counterpart of `slack.search` (`SalixIM.Provider.Slack.MessageRead`).
  It reads the local index (`SalixIM.FeishuMessageMirror`), never a Feishu
  search API, and is scoped to the caller's connect: its tenant and its app.
  The query grammar is `SalixIM.Provider.Slack.SearchQuery`'s `:feishu`
  dialect.

  Mirror-only facts ride on the response: `stale` on a hit that has a newer
  undrained observation, and `incomplete` when part of the searched range is
  not walked by the history backfill yet.
  """

  alias SalixIM.Provider.LarkSuite.MessageSearch

  @region SalixIM.Provider.LarkSuite.Region.feishu()

  @doc """
  Runs one search page. `normalize` turns a reconstructed Feishu message object
  into the same agent-facing shape `feishu.get_chat_history` returns.
  """
  @spec search(map(), map(), (map() -> map())) :: {:ok, map()} | {:error, String.t()}
  def search(connect, params, normalize),
    do: MessageSearch.search(connect, params, normalize, @region)

  @doc """
  One page of a chat or a thread out of the local index, in the shape of a
  history page, for a read Feishu refused. It holds what Feishu delivered to the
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
