defmodule SalixIM.GroupTriage.Adapter do
  @moduledoc """
  One platform of group triage (`SalixIM.GroupTriage`). The core owns
  batching, evaluation, the decision record and its audit; an adapter owns
  what differs by platform.

  `capabilities/0` declares how the platform escalates a message that needs
  more than one reply (`thread_escalation`):

  * `:task_thread`: a Task of the Group's Task agent, bound to the message's
    thread, so later replies there reach it. `escalate/4` answers
    `{:ok, task_conversation_id}`.
  * `:router_reply`: the Router gets the message and answers with its own
    tools. `escalate/4` answers `:ok`.

  The admin callbacks (`list_chats/1`, `one_chat/2`, `chat_name/2`,
  `valid_chat_id?/2`, `bot_identity/1`, `overview_fields/1`) back
  `SalixIM.GroupTriage.Admin`.
  """

  @type batch :: map()
  @type connect :: map()
  @type chat :: %{chat_id: String.t(), chat_name: String.t()}

  @callback capabilities() :: %{thread_escalation: :task_thread | :router_reply}

  @doc "The batch with each message's `sender_name` filled in where the platform can tell."
  @callback sender_names(batch(), connect(), keyword()) :: batch()

  @doc "Earlier messages of the chat or thread, for background only (may be `[]`)."
  @callback recent_context(batch(), connect(), keyword()) :: [map()]

  @doc "Bounded expression context (allowed standard/custom emojis, observed reactions, guidance)."
  @callback expression_context(batch(), connect(), [map()], keyword()) :: map()

  @doc "Validates and canonicalizes a model's `emoji_type` against `expression_context`."
  @callback resolve_emoji(map(), String.t()) :: {:ok, String.t()} | :error

  @doc "Sets one resolved emoji (standard or platform custom token) on the newest message."
  @callback react(batch(), connect(), String.t(), keyword()) :: {:ok, term()} | {:error, term()}

  @doc "Answers the newest message."
  @callback reply(batch(), connect(), String.t(), keyword()) :: {:ok, term()} | {:error, term()}

  @callback escalate(batch(), connect(), map(), keyword()) ::
              {:ok, String.t()} | :ok | {:error, term()}

  @doc """
  The Router input metadata of the batch's newest message, as the platform's
  ingress sends it, so the Router can answer that message with its own tools.
  Group triage hands a batch to the Router this way when the Swarm's Router
  runs on CMFT (`SalixIM.Ports.CmftVoice`).
  """
  @callback router_metadata(batch(), connect()) :: map()

  @doc "Whether the Router may still answer in the batch's chat (a Telegram connect's allowed chats)."
  @callback router_allowed?(batch(), connect()) :: boolean()

  @doc "Whether the Router has a tool to react to a message on the platform."
  @callback router_reacts?() :: boolean()

  @callback list_chats(connect()) ::
              {:ok, %{chats: [chat()], complete: boolean()}} | {:error, term()}
  @callback one_chat(connect(), String.t()) ::
              {:ok, %{chats: [chat()], complete: boolean()}} | {:error, term()}
  @callback chat_name(connect(), String.t()) :: String.t() | nil
  @callback valid_chat_id?(connect(), String.t()) :: boolean()

  @doc "The bot's own id on the platform; triage cannot start without it."
  @callback bot_identity(connect()) :: String.t() | nil

  @doc "Platform facts the admin overview shows for a connect."
  @callback overview_fields(connect()) :: map()

  @adapters %{
    "feishu" => SalixIM.GroupTriage.LarkSuite,
    "lark" => SalixIM.GroupTriage.LarkSuite,
    "telegram" => SalixIM.GroupTriage.Telegram
  }

  @doc "The providers group triage serves."
  def providers, do: Map.keys(@adapters)

  @doc "The adapter of `provider`."
  @spec for(String.t()) :: module()
  def for(provider), do: Map.fetch!(@adapters, provider)
end
