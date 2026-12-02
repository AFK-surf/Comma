defmodule SalixIM.LarkFiles do
  @moduledoc """
  Streams Lark message resources, cloud-document media and Minutes media into
  the agent VFS.

  Lark limits message resources to 100 MB. Downloads are streamed through
  SalixStore.Blob with backpressure and never buffered as one BEAM binary.
  """

  alias SalixIM.Provider.LarkSuite.Files

  @region SalixIM.Provider.LarkSuite.Region.lark()

  @spec max_bytes() :: pos_integer()
  def max_bytes(), do: Files.max_bytes(@region)

  @spec inbound_path(String.t(), String.t(), map()) :: String.t()
  def inbound_path(chat_id, message_id, attachment),
    do: Files.inbound_path(chat_id, message_id, attachment, @region)

  @spec file_vfs_path(String.t(), String.t(), map(), String.t()) :: String.t()
  def file_vfs_path(message_id, file_key, attachment, mime_type \\ ""),
    do: Files.file_vfs_path(message_id, file_key, attachment, mime_type, @region)

  @spec stage(
          String.t(),
          map(),
          String.t(),
          String.t(),
          String.t(),
          map()
        ) :: {:ok, map()} | {:error, term()}
  def stage(agent_id, connect, message_id, file_key, resource_type, attachment),
    do: Files.stage(agent_id, connect, message_id, file_key, resource_type, attachment, @region)

  @spec stream_to_blob(
          String.t(),
          map(),
          String.t(),
          String.t(),
          String.t()
        ) ::
          {:ok,
           %{
             ref: Blob.ref(),
             mime_type: String.t(),
             file_name: String.t(),
             size: non_neg_integer()
           }}
          | {:error, term()}
  def stream_to_blob(agent_id, connect, message_id, file_key, resource_type),
    do: Files.stream_to_blob(agent_id, connect, message_id, file_key, resource_type, @region)

  @doc """
  Stages one image or file embedded in a cloud document into the agent VFS.
  The same staging limit applies as for message resources.
  """
  @spec stage_doc_media(String.t(), map(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def stage_doc_media(agent_id, connect, document_id, file_token),
    do: Files.stage_doc_media(agent_id, connect, document_id, file_token, @region)

  @doc """
  Stages the audio or video of one Minutes recording into the agent VFS from
  the pre-signed URL Lark returned for it.
  """
  @spec stage_minute_media(String.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def stage_minute_media(agent_id, minute_token, signed_url),
    do: Files.stage_minute_media(agent_id, minute_token, signed_url, @region)

  @spec doc_media_vfs_path(String.t(), String.t(), map(), String.t()) :: String.t()
  def doc_media_vfs_path(document_id, file_token, attachment, mime_type),
    do: Files.doc_media_vfs_path(document_id, file_token, attachment, mime_type, @region)
end
