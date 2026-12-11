defmodule SalixIM.LarkMessageAck do
  @moduledoc """
  The receipt reaction on a Feishu or Lark request for the bot: one of
  `SalixIM.Provider.LarkSuite.Emojis.receipts/0`, picked by message ID, so
  requests do not all show the same emoji.

  A request is a person's message of a private chat, one that mentions the
  bot, one that answers a question card still open in its chat, or a reply
  in a group thread where one person alone talks with the bot
  (`assigned?/4`). Other group talk is delivered to the Router as before and
  gets no reaction. `SalixIM.LarkSuiteProgressCardActor` owns the reaction:
  it adds it as the Router accepts the request and removes it when the
  request's turn ends, answered or silent.
  """

  alias SalixIM.{OpenQuestionCards, ThreadPeople}
  alias SalixIM.Provider.LarkSuite.{Addressee, Emojis}
  alias SalixIM.Provider.{Feishu, Lark}

  import SalixIM.Provider.Util, only: [str: 1]

  @doc """
  Whether a delivered Feishu or Lark message is a request for the bot. A
  bot's message (`sender_type` `app` or `bot`) never is. A plain reply in a group
  thread is one only when the thread is one person's alone
  (`SalixIM.ThreadPeople`) and it mentions no one else. Every delivered
  group message is recorded there, a request or not. As before, a sender
  that does not say it is an app counts as a person.
  """
  @spec assigned?(:feishu | :lark, map(), map(), boolean()) :: boolean()
  def assigned?(provider, connect, envelope, bot_mentioned?) do
    event = envelope["event"] || %{}
    message = event["message"] || %{}

    one_on_one? =
      case ThreadPeople.lark_suite_thread(envelope) do
        {chat, root, person, root?} ->
          ThreadPeople.one_on_one?(provider, connect, chat, root, person, root?: root?)

        nil ->
          false
      end

    str(get_in(event, ["sender", "sender_type"])) not in ["app", "bot"] and
      (str(message["chat_type"]) == "p2p" or bot_mentioned? or
         OpenQuestionCards.answers_open_card?(provider, connect, envelope) or
         (one_on_one? and str(message["root_id"]) != "" and
            Addressee.for_message(connect, message) == "none"))
  end

  @doc """
  Records the author of a group message ingress drops (one that mentions
  only someone else, or is not for the bot) in its thread's people.
  """
  @spec record_dropped(:feishu | :lark, map(), map()) :: :ok
  def record_dropped(provider, connect, envelope) do
    case ThreadPeople.lark_suite_thread(envelope) do
      {chat, root, person, false} -> ThreadPeople.record(provider, connect, chat, root, person)
      _root_or_none -> :ok
    end
  end

  @doc """
  Adds the message's receipt reaction (`Emojis.receipt/1`). Answers the
  reaction ID to remove it.
  """
  @spec add(:feishu | :lark, map(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def add(provider, connect, message_id) do
    {module, api} = api(provider, "add_reaction")

    case module.call(nil, connect, api, %{
           "message_id" => message_id,
           "emoji_type" => Emojis.receipt(message_id)
         }) do
      {:ok, %{"reaction_id" => reaction_id}} when is_binary(reaction_id) and reaction_id != "" ->
        {:ok, reaction_id}

      {:ok, _result} ->
        {:error, :no_reaction_id}

      {:error, _reason} = error ->
        error
    end
  end

  @doc "Removes the receipt reaction `add/3` answered."
  @spec remove(:feishu | :lark, map(), String.t(), String.t()) :: :ok | {:error, term()}
  def remove(provider, connect, message_id, reaction_id) do
    {module, api} = api(provider, "remove_reaction")

    case module.call(nil, connect, api, %{
           "message_id" => message_id,
           "reaction_id" => reaction_id
         }) do
      {:ok, _result} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp api(:feishu, name), do: {Feishu, "feishu." <> name}
  defp api(:lark, name), do: {Lark, "lark." <> name}
end
