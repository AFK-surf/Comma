defmodule BridgeForTeams.Schema.DreamingSkillProposal do
  @moduledoc """
  A Skill that the CXO proposes for some of the Organization's `"standard"`
  Agent Swarms (`BridgeForTeams.DreamingSkillProposals`). It waits as
  `"pending"` until an Organization owner approves or rejects it. An approved
  proposal can be revoked.

  `evidence_refs` holds only references (ids and metadata) to the hits that
  led to the proposal, never message or conversation text.
  `delivery_results` maps each target Project id to its result
  (`"distributed"`, `"skipped_conflict"`, `"revoked"` or `"error"`).
  `card_recipients` are the owners asked on the `"cxo"` Swarm's Feishu or
  Lark connects, written before any card goes out; `card_messages` maps
  each recipient's open_id to the card message sent to them.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [
    type: :utc_datetime_usec,
    inserted_at: :created_at,
    autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
  ]

  @statuses ~w(pending approved rejected revoked)

  schema "dreaming_skill_proposals" do
    field :status, :string, default: "pending"
    field :skill_name, :string
    field :skill_description, :string, default: ""
    field :skill_body, :string
    field :target_project_ids, {:array, :string}, default: []
    field :evidence_refs, {:array, :map}, default: []
    field :delivery_results, :map, default: %{}
    field :card_recipients, {:array, :map}, default: []
    field :card_messages, :map, default: %{}
    field :source_window_key, :string
    field :decided_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec

    belongs_to :org, BridgeForTeams.Schema.Organization
    belongs_to :created_by_user, BridgeForTeams.Schema.User
    belongs_to :decided_by_user, BridgeForTeams.Schema.User
    belongs_to :revoked_by_user, BridgeForTeams.Schema.User

    timestamps()
  end

  @doc "The proposal statuses."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @doc "Changeset for a new proposal. The caller validated every field."
  @spec create_changeset(map()) :: Ecto.Changeset.t()
  def create_changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, [
      :org_id,
      :created_by_user_id,
      :skill_name,
      :skill_description,
      :skill_body,
      :target_project_ids,
      :evidence_refs,
      :source_window_key
    ])
    |> validate_required([:org_id, :skill_name, :skill_body, :target_project_ids])
    |> put_change(:status, "pending")
    |> unique_constraint(:source_window_key, name: :dreaming_skill_proposals_org_window_index)
  end

  @type t :: %__MODULE__{}
end
