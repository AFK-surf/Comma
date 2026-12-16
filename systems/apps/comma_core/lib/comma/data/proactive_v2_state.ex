defmodule Comma.Data.ProactiveV2State do
  @moduledoc """
  Per-profile shadow cursor, daily call counter, dedupe digests, and bounded
  shadow decisions for `Comma.ProactiveV2`.
  """
  use Ecto.Schema

  @primary_key {:profile_id, :binary_id, autogenerate: false}
  schema "comma_proactive_v2_states" do
    field(:workspace_id, :string)
    field(:user_id, :string)
    field(:state_generation, :integer, default: 0)
    field(:cursor_at, :utc_datetime_usec)
    field(:cursor_item_id, :binary_id)
    field(:last_wake_at, :utc_datetime_usec)
    field(:last_dream_at, :utc_datetime_usec)
    field(:dirty_notes_count, :integer, default: 0)
    field(:daily_call_date, :string)
    field(:daily_calls, :integer, default: 0)
    field(:daily_decision_date, :string)
    field(:daily_decisions, :integer, default: 0)
    field(:wake_locked_until, :utc_datetime_usec)
    field(:dream_locked_until, :utc_datetime_usec)
    field(:sent_digests, {:array, :map}, default: [])
    field(:shadow_decisions, {:array, :map}, default: [])

    timestamps(
      type: :utc_datetime_usec,
      autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
    )
  end
end
