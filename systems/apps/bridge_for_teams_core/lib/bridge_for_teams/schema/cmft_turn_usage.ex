defmodule BridgeForTeams.Schema.CmftTurnUsage do
  @moduledoc """
  Raw usage counts of one CMFT agent turn as its station reported it
  (`cmft_turn_usage` on `/v1/station`, `cmft.usage` on `/v1/connect`).

  The station reports counts only. CFT computes Token ROI from these rows with
  its own rules. `id` is the station's turn id, so a re-sent report is stored
  once per Project: the primary key is `(project_id, id)`, so one station's
  turn id never collides with another Project's.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  @foreign_key_type :binary_id
  @timestamps_opts [
    type: :utc_datetime_usec,
    inserted_at: :created_at,
    updated_at: false,
    autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
  ]

  @counts ~w(input_tokens output_tokens cache_read_tokens cache_write_tokens duration_ms tool_calls)a

  schema "cmft_turn_usages" do
    field :id, :string, primary_key: true
    belongs_to :project, BridgeForTeams.Schema.Project, primary_key: true
    field :org_id, :binary_id
    field :salix_group_id, :string
    field :agent_id, :string
    field :cft_session_id, :string
    field :role, :string
    field :thread_key, :string
    field :runtime, :string
    field :model, :string
    field :input_tokens, :integer, default: 0
    field :output_tokens, :integer, default: 0
    field :cache_read_tokens, :integer, default: 0
    field :cache_write_tokens, :integer, default: 0
    field :duration_ms, :integer, default: 0
    field :tool_calls, :integer, default: 0
    field :reported_by, :string
    field :occurred_at, :utc_datetime_usec

    timestamps()
  end

  def changeset(usage, attrs) do
    usage
    |> cast(
      attrs,
      [
        :id,
        :project_id,
        :org_id,
        :salix_group_id,
        :agent_id,
        :cft_session_id,
        :role,
        :thread_key,
        :runtime,
        :model,
        :reported_by,
        :occurred_at
      ] ++ @counts
    )
    |> validate_required([
      :id,
      :project_id,
      :org_id,
      :salix_group_id,
      :role,
      :reported_by,
      :occurred_at
    ])
    |> validate_length(:id, min: 1, max: 200)
    |> validate_inclusion(:role, ["router", "worker"])
    |> then(fn cs ->
      Enum.reduce(@counts, cs, &validate_number(&2, &1, greater_than_or_equal_to: 0))
    end)
  end

  @type t :: %__MODULE__{}
end
