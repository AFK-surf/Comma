defmodule Comma.Data.ProactiveTrUsage do
  @moduledoc "One counted desktop T/R read, evaluation or draft of an owner (`Comma.ProactiveTrUsage`)."
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "proactive_tr_usage" do
    field(:owner_user_id, :string)
    field(:workspace_id, :string)
    field(:kind, :string)
    field(:source_id, :string)
    field(:anchor_key, :string)
    field(:root_key, :string)
    field(:evidence_rev, :string)
    field(:used_at, :utc_datetime_usec)
  end
end
