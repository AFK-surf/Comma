defmodule SalixIM.Provider.Lark.Docs do
  @moduledoc """
  Lark cloud documents (Docx, including Docx pages in a wiki) through the
  connect's own app (`im_api.lark.*`).

  The connect's `tenant_access_token` is the default identity. The app can open a
  document only when the document is shared with a chat that includes the bot,
  shared with the app itself, or shared by link inside the tenant. A read or
  a content write (`update_doc`, `insert_doc_media`, the comment writes) that
  names a signed-in account runs as that person
  (`SalixIM.Provider.Lark.Meetings.as_account/3`), and so does an access
  request (`lark.request_doc_access`), which Lark takes only from a person and
  which also names a spreadsheet or a Base. Creating, sharing and deleting
  run as the app only.

  Lark speaks the open-platform protocol of Feishu at `open.larksuite.com`.
  Content reads and writes use the agent-oriented `docs_ai/v1` API, the same
  API the official [larksuite/cli](https://github.com/larksuite/cli) uses for
  `docs +fetch`, `+create`, and `+update`. Comments, collaborators, link
  sharing, media, and wiki discovery use the Drive, Docx block, and Wiki APIs
  that the CLI uses for the same purposes. Documents are on `larksuite.com`
  hosts; a Feishu link is refused, because it belongs to a Feishu connect.

  Writes are never retried: an ambiguous provider result is reported as an
  unknown outcome.
  """

  alias SalixIM.Provider.LarkSuite.Docs

  @region SalixIM.Provider.LarkSuite.Region.lark()

  @spec call(String.t(), map(), String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def call(agent_id, connect, api, params), do: Docs.call(agent_id, connect, api, params, @region)

  @doc """
  Parses a document URL or token. A bare token is a Docx document unless
  `type` says it is a wiki node. Only Lark (larksuite.com) hosts are accepted,
  because the connect's API base is Lark's.
  """
  @spec parse_ref(term(), term()) :: {:ok, map()} | {:error, String.t()}
  def parse_ref(ref, type), do: Docs.parse_ref(ref, type, @region)

  @doc "True for a host of Lark's web documents (`larksuite.com`)."
  @spec lark_host?(String.t()) :: boolean()
  def lark_host?(host), do: Docs.document_host?(host, @region)

  @doc "True for a host of Feishu's web documents, which a Lark connect refuses."
  @spec feishu_host?(String.t()) :: boolean()
  def feishu_host?(host),
    do: Docs.document_host?(host, SalixIM.Provider.LarkSuite.Region.feishu())

  @doc """
  Resolves a reference to the Docx object it names. A wiki node is looked up
  once; its permissions belong to the node, its content and comments to the
  Docx object.
  """
  @spec resolve(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def resolve(connect, ref), do: Docs.resolve(connect, ref, @region)
end
