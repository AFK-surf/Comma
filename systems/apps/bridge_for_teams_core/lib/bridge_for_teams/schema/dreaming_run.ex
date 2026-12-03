defmodule BridgeForTeams.Schema.DreamingRun do
  @moduledoc """
  One offline Dreaming distillation window of an Organization
  (`BridgeForTeams.DreamingDistillation`).

  `status`: `"claimed"` while the Task is being created, `"started"` once
  the distillation Task exists in the `"cxo"` Swarm (`conversation_id`),
  `"skipped"` when the live checks refused the run before anything was read
  (`reason`), and `"failed"` when the Task could not be created (the window
  is tried again). `[window_since, window_until)` is unique per
  Organization. The Task's reads count in `read_calls` and its proposals in
  `proposals`; both are bounded, and the run's authority ends at
  `expires_at`.
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [
    type: :utc_datetime_usec,
    inserted_at: :created_at,
    autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
  ]

  schema "dreaming_runs" do
    field :trigger, :string
    field :status, :string
    field :reason, :string
    field :window_since, :utc_datetime_usec
    field :window_until, :utc_datetime_usec
    field :conversation_id, :string
    field :read_calls, :integer, default: 0
    field :proposals, :integer, default: 0
    field :expires_at, :utc_datetime_usec

    belongs_to :org, BridgeForTeams.Schema.Organization
    belongs_to :actor_user, BridgeForTeams.Schema.User

    timestamps()
  end

  @type t :: %__MODULE__{}
end
