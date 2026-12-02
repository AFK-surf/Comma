defmodule SalixStore.IMProviders do
  @moduledoc false

  @doc "IM providers with a connect and a recipient identity."
  @spec connect_providers() :: [String.t()]
  def connect_providers,
    do: ~w(slack telegram feishu wechat imessage voice signal qq lark line wecom)
end
