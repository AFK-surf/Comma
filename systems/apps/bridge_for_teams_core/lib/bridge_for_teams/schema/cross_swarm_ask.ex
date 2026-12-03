defmodule BridgeForTeams.Schema.CrossSwarmAsk do
  @moduledoc """
  One question that the Router of a `"standard"` Agent Swarm (the source)
  asks another `"standard"` Swarm of the same Organization (the target), on
  behalf of a person in one of the source's chats
  (`BridgeForTeams.CrossSwarmAsks`).

  The target answers in its own Task (`target_conversation_id`); only that
  Task's last result comes back, as `draft_reply`. `source_requester_principal`
  is the sealed provider principal of the person who asked, and
  `source_reply_context` the chat where the answer goes; both are written once,
  from the source Router's verified turn, never from the model. `reply_mode`
  is the target's setting when the ask was made. `card_recipients` are the
  target's leads asked on its Feishu or Lark connects, written before any card
  goes out; `card_messages` maps each recipient to the card sent to them.
  `expires_at` is when a pending ask fails as `"expired"`: its Task has a
  bounded time to answer, and its lead a bounded time to decide.
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [
    type: :utc_datetime_usec,
    inserted_at: :created_at,
    autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
  ]

  @statuses ~w(pending_execution pending_approval delivered rejected failed)
  @reply_modes ~w(lead_approval auto_reply)

  schema "cross_swarm_asks" do
    field :source_group_id, :string
    field :target_group_id, :string
    field :source_requester_principal, :string
    field :source_reply_context, :map, default: %{}
    field :question, :string
    field :status, :string, default: "pending_execution"
    field :reply_mode, :string
    field :target_conversation_id, :string
    field :draft_reply, :string
    field :failure_reason, :string
    field :decided_at, :utc_datetime_usec
    field :card_recipients, {:array, :map}, default: []
    field :card_messages, :map, default: %{}
    field :cards_sent_at, :utc_datetime_usec
    field :source_notified_at, :utc_datetime_usec
    field :source_notify_attempts, :integer, default: 0
    field :expires_at, :utc_datetime_usec

    belongs_to :org, BridgeForTeams.Schema.Organization
    belongs_to :source_project, BridgeForTeams.Schema.Project
    belongs_to :target_project, BridgeForTeams.Schema.Project
    belongs_to :decided_by_user, BridgeForTeams.Schema.User

    timestamps()
  end

  @doc "The ask statuses."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @doc "The target Swarm's reply modes."
  @spec reply_modes() :: [String.t()]
  def reply_modes, do: @reply_modes

  @type t :: %__MODULE__{}
end
