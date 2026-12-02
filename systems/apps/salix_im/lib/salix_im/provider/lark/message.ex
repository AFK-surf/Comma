defmodule SalixIM.Provider.Lark.Message do
  @moduledoc false

  alias SalixIM.Provider.LarkSuite.Message

  @spec normalize(map()) :: map()
  defdelegate normalize(message), to: Message

  @spec text(map()) :: String.t()
  defdelegate text(message), to: Message

  @spec attachments(map()) :: [map()]
  defdelegate attachments(message), to: Message

  @spec compact_request(map()) :: {:ok, boolean(), map()} | {:error, String.t()}
  defdelegate compact_request(params), to: Message

  @spec compact_result(term()) :: term()
  defdelegate compact_result(result), to: Message
end
