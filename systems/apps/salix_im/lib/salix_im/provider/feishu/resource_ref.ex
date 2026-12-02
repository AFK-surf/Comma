defmodule SalixIM.Provider.Feishu.ResourceRef do
  @moduledoc false

  @type locator :: %{String.t() => String.t()}

  alias SalixIM.Provider.LarkSuite.ResourceRef, as: SharedResourceRef

  @region SalixIM.Provider.LarkSuite.Region.feishu()

  @spec encode(binary(), binary(), term(), term(), term()) ::
          {:ok, String.t()} | {:error, String.t()}
  def encode(scope, signing_key, message_id, file_key, resource_type),
    do: SharedResourceRef.encode(scope, signing_key, message_id, file_key, resource_type, @region)

  @spec decode(term(), binary(), binary()) :: {:ok, locator()} | {:error, String.t()}
  def decode(ref, scope, signing_key),
    do: SharedResourceRef.decode(ref, scope, signing_key, @region)
end
