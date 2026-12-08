defmodule BridgeForTeams.Schema.DashboardVersion do
  @moduledoc """
  One version of the dashboard this installation has served, and the What's
  new entry written for it (`BridgeForTeams.WhatsNew`).

  `source_digest` names the version by its source, so a release that did not
  change the dashboard is the same version. `finished_at` is set once the
  version was compared with the one before it; `entry` stays nil when nothing
  people can see changed. `source` is the compressed source, kept only until a
  newer version finishes.
  """
  use Ecto.Schema

  @primary_key {:source_digest, :string, autogenerate: false}

  schema "dashboard_versions" do
    field :source, :binary
    field :entry, :map
    field :attempts, :integer, default: 1
    field :claimed_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    field :created_at, :utc_datetime_usec
  end
end
