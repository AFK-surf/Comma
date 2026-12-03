defmodule BridgeForTeams.Schema.DreamingSchedule do
  @moduledoc """
  An Organization's offline Dreaming schedule
  (`BridgeForTeams.DreamingDistillation`): whether it is on, its period, the
  owner it runs as, and its time cursor. One row per Organization, off until
  an owner turns it on.

  `last_window_until_at` is the end of the last window that started a
  distillation Task. It only moves forward. `next_run_at` is when the worker
  takes the schedule next. `paused_reason` says why the schedule turned
  itself off (the owner lost the role, the CXO global read went off, or the
  `"cxo"` Swarm is gone).
  """
  use Ecto.Schema

  @primary_key {:org_id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id
  @timestamps_opts [
    type: :utc_datetime_usec,
    inserted_at: :created_at,
    autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
  ]

  @periods ~w(daily weekly)

  schema "dreaming_schedules" do
    field :enabled, :boolean, default: false
    field :period, :string, default: "daily"
    field :last_window_until_at, :utc_datetime_usec
    field :next_run_at, :utc_datetime_usec
    field :paused_reason, :string

    belongs_to :owner_user, BridgeForTeams.Schema.User

    timestamps()
  end

  @doc "The periods a schedule can have."
  @spec periods() :: [String.t()]
  def periods, do: @periods

  @type t :: %__MODULE__{}
end
