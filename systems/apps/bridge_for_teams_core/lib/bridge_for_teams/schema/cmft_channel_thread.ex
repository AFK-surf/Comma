defmodule BridgeForTeams.Schema.CmftChannelThread do
  @moduledoc """
  Durable mapping from a CMFT `channel_inbound` `thread_key` (v2:
  `cmft:router:<project_id>` or `cmft:worker:<project_id>:<agent_id>:<session>`;
  v1: `cft:<conversation_id>`) to its owning CFT Project, Salix group, and last
  conversation, so legacy `channel_outbound` frames from a station are strictly
  authorized and routed back. `last_station_id` is the station (or bound
  workspace device) that last accepted the thread: the next dispatch prefers it
  while it stays eligible (session affinity).
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:thread_key, :string, autogenerate: false}
  @foreign_key_type :binary_id
  @timestamps_opts [
    type: :utc_datetime_usec,
    inserted_at: :created_at,
    autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
  ]

  schema "cmft_channel_threads" do
    belongs_to :project, BridgeForTeams.Schema.Project
    field :salix_group_id, :string
    field :conversation_id, :string
    field :last_source_message_id, :string
    field :last_trusted_origin, :map, default: %{}
    field :last_station_id, :string

    timestamps()
  end

  def changeset(thread, attrs) do
    thread
    |> cast(attrs, [
      :thread_key,
      :project_id,
      :salix_group_id,
      :conversation_id,
      :last_source_message_id,
      :last_trusted_origin,
      :last_station_id
    ])
    |> validate_required([:thread_key, :project_id, :salix_group_id, :conversation_id])
    |> validate_length(:thread_key, min: 1, max: 255)
  end

  @type t :: %__MODULE__{}
end
