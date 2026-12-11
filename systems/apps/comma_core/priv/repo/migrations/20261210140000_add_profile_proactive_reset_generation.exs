defmodule Comma.Repo.Migrations.AddProfileProactiveResetGeneration do
  use Ecto.Migration

  # One counter per Routine profile that `Comma.MemberSourceItems.reset/1`
  # increments under the profile lock. A desktop T/R draft judged before a
  # reset (automatic messages turned off and on) is refused when written
  # (`Comma.ProactiveDrafts.put/3`). A constant default adds the column
  # without rewriting rows; older nodes neither read nor write it.
  def change do
    alter table(:comma_recommendation_profiles) do
      add(:proactive_reset_generation, :integer, null: false, default: 0)
    end
  end
end
