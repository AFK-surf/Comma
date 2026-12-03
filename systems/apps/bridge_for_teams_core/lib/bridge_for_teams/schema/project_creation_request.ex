defmodule BridgeForTeams.Schema.ProjectCreationRequest do
  @moduledoc """
  One org member's request for a new `"standard"` Agent Swarm while the
  Organization's strict Swarm governance is on, and an owner's decision on it
  (`BridgeForTeams.ProjectCreationRequests`).

  `requested_lead_user_id` is the person who becomes the Swarm's one explicit
  lead (the requester unless they name another member). `status` moves once
  from `"pending"` to `"approved"`, `"rejected"` or `"cancelled"`. An approved
  request names the Project it created (`created_project_id`), so it never
  creates a second one.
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

  @statuses ~w(pending approved rejected cancelled)
  @max_name 80
  @max_text 1_000

  schema "project_creation_requests" do
    field :requested_name, :string
    field :reason, :string
    field :status, :string, default: "pending"
    field :decided_at, :utc_datetime_usec
    field :decision_note, :string

    belongs_to :org, BridgeForTeams.Schema.Organization
    belongs_to :requester_user, BridgeForTeams.Schema.User
    belongs_to :requested_lead_user, BridgeForTeams.Schema.User
    belongs_to :decided_by_user, BridgeForTeams.Schema.User
    belongs_to :created_project, BridgeForTeams.Schema.Project

    timestamps()
  end

  @doc """
  Changeset for a new request. The name is trimmed and has 1 to
  #{@max_name} characters; the reason, when given, at most #{@max_text}.
  """
  @spec submit_changeset(map()) :: Ecto.Changeset.t()
  def submit_changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, [
      :org_id,
      :requester_user_id,
      :requested_lead_user_id,
      :requested_name,
      :reason
    ])
    |> update_change(:requested_name, &String.trim/1)
    |> update_change(:reason, &blank_to_nil/1)
    |> validate_required([:org_id, :requester_user_id, :requested_lead_user_id, :requested_name])
    |> validate_length(:requested_name, min: 1, max: @max_name)
    |> validate_length(:reason, max: @max_text)
    |> put_change(:status, "pending")
  end

  @doc "Changeset for a decision on a pending request."
  @spec decide_changeset(t(), map()) :: Ecto.Changeset.t()
  def decide_changeset(request, attrs) do
    request
    |> cast(attrs, [
      :status,
      :decided_by_user_id,
      :decided_at,
      :decision_note,
      :created_project_id
    ])
    |> update_change(:decision_note, &blank_to_nil/1)
    |> validate_inclusion(:status, @statuses)
    |> validate_length(:decision_note, max: @max_text)
    |> check_constraint(:status, name: :project_creation_requests_status_valid)
    |> unique_constraint(:created_project_id)
  end

  @doc "The request statuses."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(value), do: value

  @type t :: %__MODULE__{}
end
