defmodule SalixIM.TestSupport.HomeAudience do
  @moduledoc """
  Every Feishu and Lark chat and person of a test is of the organization
  itself. A test about external chats names `SalixIM.LarkAudience` instead and
  answers its reads.
  """

  @behaviour SalixIM.LarkAudience

  @impl true
  def chat_external(_connect, _chat_id), do: false

  @impl true
  def person_external(_connect, _open_id), do: false
end
