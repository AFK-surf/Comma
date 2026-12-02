defmodule SalixIM.Provider.Feishu.Docs do
  @moduledoc """
  Feishu cloud documents (Docx, including Docx pages in a wiki) through the
  connect's own tenant app.

  The connect's `tenant_access_token` is the default identity. The app can open a
  document only when the document is shared with a chat that includes the bot,
  shared with the app itself, or shared by link inside the tenant. A read or
  a content write (`update_doc`, `insert_doc_media`, the comment writes) that
  names a signed-in account runs as that person
  (`SalixIM.Provider.Feishu.Meetings.as_account/3`), and so does an access
  request (`feishu.request_doc_access`), which Feishu takes only from a person and
  which also names a spreadsheet or a Base. Creating, sharing and deleting
  run as the app only.

  Content reads and writes use Feishu's agent-oriented `docs_ai/v1` API, the
  same API the official [larksuite/cli](https://github.com/larksuite/cli) uses
  for `docs +fetch`, `+create`, and `+update`. Comments, collaborators, link
  sharing, media, and wiki discovery use the Drive, Docx block, and Wiki APIs
  that the CLI uses for the same purposes.

  Writes are never retried: an ambiguous provider result is reported as an
  unknown outcome.
  """

  alias SalixIM.Provider.LarkSuite.Docs

  @region SalixIM.Provider.LarkSuite.Region.feishu()

  @spec call(String.t(), map(), String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def call(agent_id, connect, api, params), do: Docs.call(agent_id, connect, api, params, @region)

  @doc """
  Parses a document URL or token. A bare token is a Docx document unless
  `type` says it is a wiki node. Only Feishu (feishu.cn, larkoffice.com) hosts
  are accepted, because the connect's API base is Feishu's.
  """
  @spec parse_ref(term(), term()) :: {:ok, map()} | {:error, String.t()}
  def parse_ref(ref, type), do: Docs.parse_ref(ref, type, @region)

  @doc """
  Resolves a reference to the Docx object it names. A wiki node is looked up
  once; its permissions belong to the node, its content and comments to the
  Docx object.
  """
  @spec resolve(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def resolve(connect, ref), do: Docs.resolve(connect, ref, @region)
end
