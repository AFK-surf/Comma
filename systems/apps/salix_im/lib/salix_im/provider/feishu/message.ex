defmodule SalixIM.Provider.Feishu.Message do
  @moduledoc false

  alias SalixIM.Provider.LarkSuite.Message

  @spec normalize(map()) :: map()
  defdelegate normalize(message), to: Message

  @spec text(map()) :: String.t()
  defdelegate text(message), to: Message

  @doc """
  Whether `text` shows anything once empty paragraph markup is removed. Some
  Feishu clients send `<p>@_user_1 </p>`, so a message that only mentions the
  bot leaves `<p> </p>` behind.
  """

  @spec visible_text?(String.t()) :: boolean()

  def visible_text?(text) when is_binary(text),
    do: ~r{</?(?:p|br|div|span)\s*/?>}i |> Regex.replace(text, "") |> String.trim() != ""

  def visible_text?(_text), do: false

  @spec attachments(map()) :: [map()]
  defdelegate attachments(message), to: Message

  @spec compact_request(map()) :: {:ok, boolean(), map()} | {:error, String.t()}
  defdelegate compact_request(params), to: Message

  @spec compact_result(term()) :: term()
  defdelegate compact_result(result), to: Message
end
