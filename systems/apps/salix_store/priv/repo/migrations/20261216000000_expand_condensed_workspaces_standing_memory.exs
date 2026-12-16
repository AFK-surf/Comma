defmodule SalixStore.Repo.Migrations.ExpandCondensedWorkspacesStandingMemory do
  use Ecto.Migration

  # Adds `policy_epoch` and `standing_memories` in place while keeping the
  # `[:group_id]` primary key unchanged for rolling-upgrade safety with existing
  # Group Condensed Workspace readers/writers and tenant erasure.
  # PG 17 metadata-only ADD COLUMN with constant non-null defaults takes no
  # table rewrite and no new indexes.
  def change do
    alter table(:condensed_workspaces) do
      add_if_not_exists(:policy_epoch, :bigint, null: false, default: 0)
      add_if_not_exists(:standing_memories, :map, null: false, default: %{})
    end
  end
end
