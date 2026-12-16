defmodule Comma.Data.ProactiveV2Note do
  @moduledoc """
  One disposable tiered note (hot tier, warm archive, closed, invalidated, or
  merged) for `Comma.ProactiveV2`. Stores a server-copied verbatim source anchor
  and provenance arrays for atomic revocation.
  """
  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}
  schema "comma_proactive_v2_notes" do
    field(:profile_id, :binary_id)
    field(:workspace_id, :string)
    field(:user_id, :string)
    field(:lane, :string)
    field(:kind, :string, default: "observation")
    field(:status, :string, default: "open")
    field(:text, :string)
    field(:speaker_tag, :string, default: "BY_OTHER")
    field(:trust, :string, default: "trusted")
    field(:visibility, :string, default: "public")
    field(:cite_ids, {:array, :string}, default: [])
    field(:source_ids, {:array, :string}, default: [])
    field(:toolkits, {:array, :string}, default: [])
    field(:anchor, :map, default: %{})
    field(:check_at, :date)
    field(:when_to_act, :string)
    field(:valid_at, :utc_datetime_usec)
    field(:invalid_at, :utc_datetime_usec)
    field(:invalid_reason, :string)
    field(:from_dream, :boolean, default: false)

    timestamps(
      type: :utc_datetime_usec,
      autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
    )
  end
end
