defmodule Comma.Repo.Migrations.AddLaneBaselinesToMemberSourceStates do
  use Ecto.Migration

  def change do
    alter table(:comma_member_source_states) do
      add(:lane_baselines, :map, default: %{}, null: false)
    end
  end
end
