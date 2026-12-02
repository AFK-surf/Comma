defmodule BridgeForTeams.Schema.OrgMembership do
  @moduledoc """
  Org-level RBAC grant (design §5 `org_memberships`). role: owner|admin|member.

  `personal_comma_user_id` is the member's own personal Comma account, linked
  by the member from both sides (`BridgeForTeams.PersonalBridge`).
  `personal_link_version` advances on each link, unlink and erase, so a
  snapshot of `(id, personal_link_version)` stops matching once the link
  changes; removing the member deletes the row, and a rejoin gets a new `id`.
  Only `personal_link_changeset/2` writes these columns.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [
    type: :utc_datetime_usec,
    inserted_at: :created_at,
    updated_at: false,
    autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
  ]

  @roles ~w(owner admin member)

  schema "org_memberships" do
    field :role, :string
    field :personal_comma_user_id, :string
    field :personal_link_version, :integer, default: 1
    field :personal_linked_at, :utc_datetime_usec
    belongs_to :org, BridgeForTeams.Schema.Organization
    belongs_to :user, BridgeForTeams.Schema.User

    timestamps()
  end

  @doc "The valid org roles."
  @spec roles() :: [String.t()]
  def roles, do: @roles

  @doc "Changeset for an org membership. unique(org_id, user_id)."
  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(m, attrs) do
    m
    |> cast(attrs, [:org_id, :user_id, :role])
    |> validate_required([:org_id, :user_id, :role])
    |> validate_inclusion(:role, @roles)
    |> unique_constraint([:org_id, :user_id])
  end

  @doc """
  Link (`comma_user_id`) or unlink (`nil`) the member's personal Comma
  account. Every change advances `personal_link_version`.
  """
  @spec personal_link_changeset(t(), String.t() | nil, DateTime.t()) :: Ecto.Changeset.t()
  def personal_link_changeset(%__MODULE__{} = m, comma_user_id, now) do
    m
    |> change(
      personal_comma_user_id: comma_user_id,
      personal_linked_at: if(is_nil(comma_user_id), do: nil, else: now),
      personal_link_version: (m.personal_link_version || 1) + 1
    )
    |> unique_constraint([:org_id, :personal_comma_user_id],
      name: :org_memberships_org_personal_comma_user_uidx,
      message: "is another member's personal Comma account"
    )
  end

  @type t :: %__MODULE__{}
end
