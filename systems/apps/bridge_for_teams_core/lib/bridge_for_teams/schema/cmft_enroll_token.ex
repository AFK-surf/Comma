defmodule BridgeForTeams.Schema.CmftEnrollToken do
  @moduledoc """
  Single-use enrollment token issued for a CMFT L4ES sandbox so its Pion
  station can enroll via `POST /v1/comma/stations/enroll` into its CFT Project's
  Salix group.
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

  schema "cmft_enroll_tokens" do
    belongs_to :org, BridgeForTeams.Schema.Organization
    belongs_to :project, BridgeForTeams.Schema.Project
    belongs_to :sandbox, BridgeForTeams.Schema.CmftSandbox

    field :tenant_id, :string
    field :group_id, :string
    field :enroller_user_id, :string
    field :name, :string
    field :secret_hash, :binary
    field :max_uses, :integer, default: 1
    field :uses_count, :integer, default: 0
    field :expires_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec

    timestamps()
  end

  def changeset(token, attrs) do
    token
    |> cast(attrs, [
      :org_id,
      :project_id,
      :sandbox_id,
      :tenant_id,
      :group_id,
      :enroller_user_id,
      :name,
      :secret_hash,
      :max_uses,
      :uses_count,
      :expires_at,
      :revoked_at
    ])
    |> validate_required([
      :org_id,
      :project_id,
      :sandbox_id,
      :tenant_id,
      :group_id,
      :enroller_user_id,
      :name,
      :secret_hash,
      :max_uses,
      :uses_count,
      :expires_at
    ])
    |> validate_number(:max_uses, greater_than_or_equal_to: 1)
    |> validate_number(:uses_count, greater_than_or_equal_to: 0)
  end

  @type t :: %__MODULE__{}
end
