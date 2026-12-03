defmodule BridgeForTeams.Repo.Migrations.AddProjectKind do
  use Ecto.Migration

  # Expand only. A Project's `kind` is set when it is created and never
  # changed (`BridgeForTeams.Schema.Project`). Existing rows and rows that old
  # releases insert take `"standard"`. An organization has at most one active
  # `"cxo"` and one active `"privacy"` Project; an archived one frees the slot.
  def change do
    alter table(:projects) do
      add :kind, :string, null: false, default: "standard"
    end

    create constraint(:projects, :projects_kind_valid,
             check: "kind IN ('standard', 'privacy', 'cxo')"
           )

    create unique_index(:projects, [:org_id],
             name: :projects_org_active_cxo_index,
             where: "kind = 'cxo' AND archived_at IS NULL"
           )

    create unique_index(:projects, [:org_id],
             name: :projects_org_active_privacy_index,
             where: "kind = 'privacy' AND archived_at IS NULL"
           )
  end
end
