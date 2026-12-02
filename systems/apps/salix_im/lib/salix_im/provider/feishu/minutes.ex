defmodule SalixIM.Provider.Feishu.Minutes do
  @moduledoc """
  Feishu Minutes (妙记) through the connect's own tenant app.

  The bot reads a recording's details, AI summary, todos, chapters, keywords,
  transcript, and media, and can search recordings it can see. Feishu offers
  Minutes edits only to a user identity, so this app does not edit them. The
  bot sees a recording only when it is shared with a chat that includes the
  bot, with the app, or by link inside the tenant; otherwise it can ask the
  owner for access.

  Request shapes follow the official
  [larksuite/cli](https://github.com/larksuite/cli) `minutes` shortcuts.
  """

  alias SalixIM.Provider.LarkSuite.Minutes

  @region SalixIM.Provider.LarkSuite.Region.feishu()

  @spec call(String.t(), map(), String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def call(agent_id, connect, api, params),
    do: Minutes.call(agent_id, connect, api, params, @region)

  @doc "Parses a Minutes URL (/minutes/<token>) or a bare minute token."
  @spec minute_token(term()) :: {:ok, String.t()} | {:error, String.t()}
  def minute_token(input), do: Minutes.minute_token(input, @region)

  @doc false
  defdelegate time_param(value, bound), to: Minutes

  @doc false
  defdelegate ids(value), to: Minutes
end
