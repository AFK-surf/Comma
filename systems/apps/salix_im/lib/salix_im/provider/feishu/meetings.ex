defmodule SalixIM.Provider.Feishu.Meetings do
  @moduledoc """
  Feishu meetings, AI meeting notes and recordings, and the documents and wiki
  pages there are, found and read as the app or as a person who signed in
  (`im_api.feishu.*`, `SalixIM.Ports.FeishuUserAccounts`), so the bot needs no
  link.

  Without `account`, a search (`feishu.search_docs`, `feishu.list_drive_files`,
  `feishu.search_meetings`) runs as the app and then as every active account,
  and a read (`feishu.get_meeting`, `feishu.get_note`) tries the app and then each
  account until one may see the meeting; `account=app` is the app alone. A
  person sees what they took part in or may open, the app what was shared
  with it. A unified note's transcript is given only to a person. What the
  search finds is read with the document, wiki and Minutes operations and the
  same `account`.

  Request shapes follow the official
  [larksuite/cli](https://github.com/larksuite/cli) `vc`, `note`,
  `docs +search` and `drive` shortcuts. A result is labelled with the people Feishu names for it: the
  meeting's participants, or else the account that read it.
  """

  alias SalixIM.Provider.LarkSuite.Meetings

  @region SalixIM.Provider.LarkSuite.Region.feishu()

  @spec call(String.t(), map(), String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def call(agent_id, connect, api, params),
    do: Meetings.call(agent_id, connect, api, params, @region)

  @doc """
  The connect acting as the signed-in account `alias_name` of its Group.
  Other Feishu operations use it when the request names an `account`.
  """
  @spec as_account(String.t(), map(), String.t(), keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def as_account(agent_id, connect, alias_name, opts \\ []),
    do: Meetings.as_account(agent_id, connect, alias_name, @region, opts)
end
