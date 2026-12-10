defmodule BridgeForTeams.Schema.CmftSandbox do
  @moduledoc """
  L4ES sandbox running a long-lived Pion station (`stillfail-station-pion`)
  bound to a CFT Project (Swarm).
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

  @states ~w(provisioning running stopped restarting error deleting deleted)
  @desired_states ~w(running stopped deleted)

  schema "cmft_sandboxes" do
    belongs_to :org, BridgeForTeams.Schema.Organization
    belongs_to :project, BridgeForTeams.Schema.Project

    field :salix_tenant_id, :string
    field :salix_group_id, :string
    field :sandbox_name, :string
    field :image, :string
    field :size, :string, default: "standard"
    field :state, :string, default: "provisioning"
    field :desired_state, :string, default: "running"
    field :station_id, :string
    field :bound_station_enrolled_at_us, :integer
    field :delete_attempt_seq, :integer, default: 0
    field :binding_seq, :integer, default: 0
    field :last_enroll_rollback, :map
    field :enroll_token_id, :binary_id
    field :profile_revision, :integer, default: 1
    field :applied_profile_revision, :integer
    field :profile_sync_error, :string
    field :last_l4es_state, :string
    field :last_error, :string
    field :last_synced_at, :utc_datetime_usec

    timestamps()
  end

  def states, do: @states
  def desired_states, do: @desired_states

  def changeset(sandbox, attrs) do
    sandbox
    |> cast(attrs, [
      :org_id,
      :project_id,
      :salix_tenant_id,
      :salix_group_id,
      :sandbox_name,
      :image,
      :size,
      :state,
      :desired_state,
      :station_id,
      :bound_station_enrolled_at_us,
      :delete_attempt_seq,
      :binding_seq,
      :last_enroll_rollback,
      :enroll_token_id,
      :profile_revision,
      :applied_profile_revision,
      :profile_sync_error,
      :last_l4es_state,
      :last_error,
      :last_synced_at
    ])
    |> validate_required([
      :org_id,
      :project_id,
      :salix_tenant_id,
      :salix_group_id,
      :sandbox_name,
      :size,
      :state,
      :desired_state
    ])
    |> validate_inclusion(:state, @states)
    |> validate_inclusion(:desired_state, @desired_states)
    |> validate_length(:sandbox_name, min: 5, max: 63)
    |> unique_constraint(:sandbox_name, name: :cmft_sandboxes_sandbox_name_index)
    |> unique_constraint(:station_id, name: :cmft_sandboxes_station_id_unique_idx)
  end

  @type t :: %__MODULE__{}
end
