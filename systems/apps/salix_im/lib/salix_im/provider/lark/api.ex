defmodule SalixIM.Provider.Lark.API do
  @moduledoc """
  Narrow Req-based adapter for the Lark OpenAPI surface used by Salix IM.

  Lark is the open platform at `open.larksuite.com`. It publishes no Elixir
  server SDK, so the HTTP surface the bot needs is kept here. A Lark connect
  carries its own app credentials: the App ID and App Secret are fields of the
  connect, and every call is made as that app.
  """

  use SystemsRuntime.Server

  alias SalixIM.Provider.LarkSuite.API

  @region SalixIM.Provider.LarkSuite.Region.lark()

  def start_link(_opts), do: SystemsRuntime.Server.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true

  def init(:ok), do: API.init_cache(@region)

  @doc """
  The connect acting as one person who signed in to its app
  (`SalixIM.LarkUserAccounts`): every call made with it carries that
  person's user access token instead of the app's tenant access token, so
  Lark answers with what that person may see.
  """
  @spec as_user(map(), String.t()) :: map()
  defdelegate as_user(connect, user_access_token), to: API

  @spec tenant_access_token(map()) :: {:ok, String.t()} | {:error, String.t()}
  def tenant_access_token(connect), do: API.tenant_access_token(connect, @region)

  @doc "The App ID of the connect's app."
  @spec app_id(map()) :: {:ok, String.t()} | {:error, String.t()}
  def app_id(connect), do: API.app_id(connect, @region)

  @doc """
  Derives the key that signs this connect's resource references
  (`SalixIM.Provider.Lark.ResourceRef`) from the connect's App Secret.
  """
  @spec resource_ref_signing_key(map()) :: {:ok, binary()} | {:error, String.t()}
  def resource_ref_signing_key(connect), do: API.resource_ref_signing_key(connect, @region)

  @doc false
  def reset_token_cache(), do: API.reset_token_cache(@region)

  @spec get(map(), String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def get(connect, path, params \\ %{}), do: API.get(connect, path, params, @region)

  @spec post(map(), String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def post(connect, path, body), do: API.post(connect, path, body, @region)

  @doc """
  A POST that only reads, such as a document fetch. It gets the bounded read
  retries of `get/3`, because a repeat cannot change what Lark holds.
  """
  @spec post_read(map(), String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def post_read(connect, path, body), do: API.post_read(connect, path, body, @region)

  @spec put(map(), String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def put(connect, path, body), do: API.put(connect, path, body, @region)

  @spec patch(map(), String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def patch(connect, path, body), do: API.patch(connect, path, body, @region)

  @spec delete(map(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def delete(connect, path), do: API.delete(connect, path, @region)

  @spec delete(map(), String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def delete(connect, path, body), do: API.delete(connect, path, body, @region)

  @spec upload_image(map(), String.t(), Enumerable.t(), non_neg_integer()) ::
          {:ok, String.t()} | {:error, String.t()}
  def upload_image(connect, filename, stream, size),
    do: API.upload_image(connect, filename, stream, size, @region)

  @spec upload_file(map(), String.t(), Enumerable.t(), non_neg_integer()) ::
          {:ok, String.t()} | {:error, String.t()}
  def upload_file(connect, filename, stream, size),
    do: API.upload_file(connect, filename, stream, size, @region)

  @doc """
  Uploads one image or file into a cloud document. `parent_node` is the empty
  document block that receives it, and the document id routes the upload.
  """
  @spec upload_doc_media(
          map(),
          String.t(),
          Enumerable.t(),
          non_neg_integer(),
          String.t(),
          String.t(),
          String.t()
        ) :: {:ok, String.t()} | {:error, String.t()}
  def upload_doc_media(connect, filename, stream, size, parent_type, parent_node, document_id),
    do:
      API.upload_doc_media(
        connect,
        filename,
        stream,
        size,
        parent_type,
        parent_node,
        document_id,
        @region
      )

  @doc "Authenticated streaming download for a resource embedded in a Lark message."
  @spec stream_message_resource(
          map(),
          String.t(),
          String.t(),
          String.t(),
          function()
        ) :: {:ok, Req.Response.t()} | {:error, term()}
  def stream_message_resource(connect, message_id, file_key, resource_type, into),
    do: API.stream_message_resource(connect, message_id, file_key, resource_type, into, @region)

  @doc "Authenticated streaming GET for a binary resource, such as cloud-document media."
  @spec stream_get(map(), String.t(), map(), function()) ::
          {:ok, Req.Response.t()} | {:error, term()}
  def stream_get(connect, path, params, into),
    do: API.stream_get(connect, path, params, into, @region)

  @doc """
  Streaming GET of a pre-signed HTTPS URL that Lark returned, such as a
  Minutes media link. The URL carries its own authorization, so no app token
  is sent to it.
  """
  @spec stream_signed_url(String.t(), function()) :: {:ok, Req.Response.t()} | {:error, term()}
  def stream_signed_url(signed_url, into), do: API.stream_signed_url(signed_url, into, @region)

  @doc """
  Whether a Lark error refuses the app an operation because the chat has
  members of another organization. Scopes do not change that.
  """
  @spec external_chat_rejected?(term()) :: boolean()
  defdelegate external_chat_rejected?(reason), to: API

  @doc """
  The scope a Lark error says the app lacks, or nil: `230027 ... need
  scope: X`, or `99991672 ... One of the following scopes is required: [X,
  ...]`, whose first is the one the app asks for. Asking again cannot succeed
  until the app has it.
  """
  @spec missing_scope(term()) :: String.t() | nil
  defdelegate missing_scope(reason), to: API

  @doc """
  Maps a Lark response code to a safe, actionable operator error. A nil `msg`
  leaves the message out; a `log_id` (Lark's request id) is appended.
  """
  @spec provider_error(term(), term(), integer(), String.t() | nil) :: String.t()
  def provider_error(code, msg, status, log_id \\ nil),
    do: API.provider_error(code, msg, status, log_id, @region)
end
