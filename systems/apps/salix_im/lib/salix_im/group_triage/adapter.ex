defmodule SalixIM.GroupTriage.Adapter do
  @moduledoc """
  One platform of group triage (`SalixIM.GroupTriage`). The core owns
  batching, evaluation, the decision record and its audit; an adapter owns
  what differs by platform.

  `capabilities/0` declares how the platform escalates a message that needs
  more than one reply (`thread_escalation`):

  * `:task_thread`: a private, read-only investigation Task
    (`SalixIM.GroupTriageTask`); nothing is written to the chat until its
    result comes back to the batch. `escalate/4` answers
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

  @doc """
  Whether the chat may have members from outside the organization: `false`
  only when the platform, read live, says it has none. Anything else, an
  unreadable chat included, is `true`, and triage then neither reads nor
  writes the team's description and project knowledge for it.
  """
  @callback external_chat?(batch(), connect(), keyword()) :: boolean()

  @doc "Answers the newest message."
  @callback reply(batch(), connect(), String.t(), keyword()) :: {:ok, term()} | {:error, term()}

  @doc """
  Reads the chat or thread again right before triage writes to it: whether
  the newest message is still there, unchanged, with nobody writing after it.
  An unreadable chat answers `false`, so nothing is written.
  """
  @callback current?(batch(), connect(), keyword()) :: boolean()

  @callback escalate(batch(), connect(), map(), keyword()) ::
              {:ok, String.t()} | :ok | {:error, term()}

  @doc """
  The Router input metadata of the batch's newest message, as the platform's
  ingress sends it, so the Router can answer that message with its own tools.
  Group triage hands a batch to the Router this way when the Swarm's Router
  runs on CMFT (`SalixIM.Ports.CmftVoice`).
  """
  @callback router_metadata(batch(), connect()) :: map()

  @doc """
  Other work that already answers the batch's thread, read before
  evaluation: `{:silence, reason}` keeps the batch silent with no
  evaluation; `{:ok, state}` gives the evaluator that work's state (`nil`
  for none) — for ordinary `:triage`, only in a chat without outside
  members; for an AI colleague (`:operator`), whenever all
  triggering senders in the batch prove `:internal_only` (human senders,
  plus live-verified workspace root bots/apps on Slack; internal
  evaluation and Router-handoff input only, never posted directly to the
  chat).
  """
  @callback coordination(batch(), connect(), keyword()) ::
              {:silence, String.t()} | {:ok, map() | nil}

  @doc """
  Whether a Router hand-off of the batch carries its thread's recent history
  (`router_thread_pre_delivery/4`): a thread reply in a thread the Router does
  not already take part in.
  """
  @callback wants_router_thread_context?(batch(), connect()) :: boolean()

  @doc "The batch's `recent_context` as one untrusted Router pre-delivery, or `nil` when empty."
  @callback router_thread_pre_delivery(batch(), connect(), [map()], String.t()) :: map() | nil

  @doc "Formats message text for Router display only without mutating stored or queried text."
  @callback format_display_text(batch(), connect(), String.t(), [map()]) :: String.t()

  @optional_callbacks coordination: 3,
                      wants_router_thread_context?: 2,
                      router_thread_pre_delivery: 4,
                      format_display_text: 4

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
    "telegram" => SalixIM.GroupTriage.Telegram,
    "slack" => SalixIM.GroupTriage.Slack
  }

  @doc "The providers group triage serves."
  def providers, do: Map.keys(@adapters)

  @doc "The adapter of `provider`."
  @spec for(String.t()) :: module()
  def for(provider), do: Map.fetch!(@adapters, provider)
end
