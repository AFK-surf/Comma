defmodule BridgeForTeams.Schema.OrgMemberCommaBinding do
  @moduledoc """
  Organization member binding to a Team Comma Workspace (`org_member_comma_bindings`).

  Tracks the consent-gated lifecycle (`pending_signup` -> `pending_acceptance` ->
  `provisioning` -> `active` -> `suspended` | `unbound`) and a monotonically
  increasing `binding_version` used to fence out-of-order cross-database
  provision and revocation calls.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @statuses ~w(pending_signup pending_acceptance provisioning active suspended unbound)

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [
    type: :utc_datetime_usec,
    inserted_at: :created_at,
    autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
  ]

  schema "org_member_comma_bindings" do
    field :comma_email, :string
    field :comma_user_id, :string
    field :team_workspace_id, :string
    field :team_billing_account_id, :string
    field :binding_version, :integer, default: 1
    field :status, :string
    field :bound_at, :utc_datetime_usec
    field :accepted_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec
    # When the binding last became `active` (stamped by `changeset/2`); nil
    # for a binding made active before the column. CXO global read shows the
    # Team Workspace from then on, never earlier (`BridgeForTeams.CxoGlobalRead`).
    field :activated_at, :utc_datetime_usec
    # Monthly credit cap chosen at invitation; applied when the workspace activates.
    field :initial_cap_credits, :integer

    belongs_to :org, BridgeForTeams.Schema.Organization
    belongs_to :user, BridgeForTeams.Schema.User
    belongs_to :bound_by_user, BridgeForTeams.Schema.User

    timestamps()
  end

  @doc "Valid binding statuses."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @doc "Normalize an email address to trimmed lowercase."
  @spec normalize_email(term()) :: String.t() | nil
  def normalize_email(email) when is_binary(email) do
    case email |> String.trim() |> String.downcase() do
      "" -> nil
      normalized -> normalized
    end
  end

  def normalize_email(_), do: nil

  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(binding, attrs) do
    binding
    |> cast(attrs, [
      :org_id,
      :user_id,
      :comma_email,
      :comma_user_id,
      :team_workspace_id,
      :team_billing_account_id,
      :binding_version,
      :status,
      :bound_by_user_id,
      :bound_at,
      :accepted_at,
      :revoked_at,
      :initial_cap_credits
    ])
    |> update_change(:comma_email, &normalize_email/1)
    |> update_change(:comma_user_id, &blank_to_nil/1)
    |> update_change(:team_workspace_id, &blank_to_nil/1)
    |> update_change(:team_billing_account_id, &blank_to_nil/1)
    |> validate_required([:org_id, :user_id, :comma_email, :binding_version, :status])
    |> validate_inclusion(:status, @statuses)
    |> validate_number(:binding_version, greater_than_or_equal_to: 1)
    |> validate_number(:initial_cap_credits, greater_than_or_equal_to: 0)
    |> stamp_activation()
    |> prepare_changes(&BridgeForTeams.CxoGlobalRead.after_binding_change/1)
    |> unique_constraint([:org_id, :user_id],
      name: :org_member_comma_bindings_org_id_user_id_index
    )
    |> unique_constraint([:org_id, :comma_user_id],
      name: :org_member_comma_bindings_org_comma_user_active_idx
    )
    |> unique_constraint([:org_id, :comma_email],
      name: :org_member_comma_bindings_org_comma_email_active_idx
    )
  end

  defp stamp_activation(changeset) do
    if get_change(changeset, :status) == "active",
      do: put_change(changeset, :activated_at, SystemsClock.timestamp(:utc_datetime_usec)),
      else: changeset
  end

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(value), do: value

  @type t :: %__MODULE__{}
end
