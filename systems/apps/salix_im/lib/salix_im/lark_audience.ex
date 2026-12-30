defmodule SalixIM.LarkAudience do
  @moduledoc """
  Whether a Feishu or Lark chat, or a person who wrote to the bot, is outside
  the organization, read live from Feishu or Lark
  (`SalixIM.PrivacyCftRouter`).

  Every answer is `false` (inside), `true` (outside) or `:unknown` when it
  cannot be read. A caller treats `:unknown` as outside, unless it holds an
  earlier answer.
  """

  alias SalixIM.{ConversationAudience, OperatorAudience}

  @type answer :: boolean() | :unknown

  @callback chat_external(map(), String.t()) :: answer()
  @callback person_external(map(), String.t()) :: answer()

  @behaviour __MODULE__

  @doc "The configured reader; this module unless a test names another."
  @spec reader() :: module()
  def reader, do: SystemsRuntime.get_env(:salix_im, :lark_audience_mod, __MODULE__)

  @impl true
  def chat_external(%{"provider" => provider} = connect, chat_id) do
    if ConversationAudience.trusted_internal_chat?(connect, chat_id) do
      false
    else
      case api(provider).get(connect, "/im/v1/chats/#{URI.encode_www_form(chat_id)}") do
        {:ok, %{"external" => false}} ->
          false

        {:ok, %{"external" => true} = chat} ->
          if chat["chat_mode"] != "p2p" and
               ConversationAudience.external_lark_group_trusted?(connect, chat_id),
             do: false,
             else: true

        _unreadable ->
          :unknown
      end
    end
  end

  @impl true
  def person_external(connect, open_id) do
    if ConversationAudience.trusted_external_user?(connect, open_id) do
      false
    else
      case OperatorAudience.classify_lark_person(connect, "open_id", open_id) do
        :internal_only -> false
        :external -> true
        _unreadable -> :unknown
      end
    end
  end

  defp api("feishu"), do: SalixIM.Provider.Feishu.API
  defp api("lark"), do: SalixIM.Provider.Lark.API
end
