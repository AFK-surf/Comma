defmodule SalixIM.Provider.Lark.ResourceRef do
  @moduledoc """
  The signed reference of one file or image of a Lark message.

  A history page gives each attachment a `resource_ref`, and
  `lark.fetch_message_resource` takes it back. The reference holds the
  message, the file key and the kind, and a MAC over them and the scope of
  the connect that listed it, so a reference of one connect is refused by
  another before anything is read from Lark.
  """

  @type locator :: %{String.t() => String.t()}

  alias SalixIM.Provider.LarkSuite.ResourceRef, as: SharedResourceRef

  @region SalixIM.Provider.LarkSuite.Region.lark()

  @spec encode(binary(), binary(), term(), term(), term()) ::
          {:ok, String.t()} | {:error, String.t()}
  def encode(scope, signing_key, message_id, file_key, resource_type),
    do: SharedResourceRef.encode(scope, signing_key, message_id, file_key, resource_type, @region)

  @spec decode(term(), binary(), binary()) :: {:ok, locator()} | {:error, String.t()}
  def decode(ref, scope, signing_key),
    do: SharedResourceRef.decode(ref, scope, signing_key, @region)
end
