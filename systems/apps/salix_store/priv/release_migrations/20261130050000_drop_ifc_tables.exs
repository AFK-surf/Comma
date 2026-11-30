defmodule SalixStore.Repo.Migrations.DropIfcTables do
  @moduledoc """
  Retire the information-flow tables: `ifc_scope_labels`, `ifc_tag_clearances`,
  `ifc_principal_facts`, `ifc_scope_facts`, `ifc_scope_members` and
  `ifc_receipts`. Information-flow control is removed, and no runtime after
  that release reads or writes them.

  Before a contract operation selects this step, the operator confirms that
  every running instance of the environment is on a release without
  information-flow control. `down` creates the tables again, empty.
  """
  use Ecto.Migration

  @tables ~w(ifc_scope_labels ifc_tag_clearances ifc_principal_facts ifc_scope_facts
             ifc_scope_members ifc_receipts)

  def up do
    execute("SET LOCAL lock_timeout = '5s'")
    Enum.each(@tables, &execute("DROP TABLE IF EXISTS #{&1}"))
  end

  def down do
    create table(:ifc_scope_labels, primary_key: false) do
      add(:tenant_id, :text, primary_key: true)
      add(:group_id, :text, primary_key: true)
      add(:connect_id, :text, primary_key: true)
      add(:scope_id, :text, primary_key: true)
      add(:tags, {:array, :text}, null: false, default: [])
      add(:audience_mode, :text, null: false, default: "space")
      add(:sealed, :boolean, null: false, default: false)
      add(:revision, :bigint, null: false, default: 1)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create table(:ifc_tag_clearances, primary_key: false) do
      add(:tenant_id, :text, primary_key: true)
      add(:group_id, :text, primary_key: true)
      add(:connect_id, :text, primary_key: true)
      add(:tag, :text, primary_key: true)
      add(:principal_key, :text, primary_key: true)
      add(:revision, :bigint, null: false, default: 1)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(index(:ifc_tag_clearances, [:tenant_id, :group_id, :connect_id, :tag]))

    create table(:ifc_principal_facts, primary_key: false) do
      add(:tenant_id, :text, primary_key: true)
      add(:group_id, :text, primary_key: true)
      add(:connect_id, :text, primary_key: true)
      add(:user_id, :text, primary_key: true)
      add(:placement_observed, :text)
      add(:placement_override, :text)
      add(:revision, :bigint, null: false, default: 1)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create table(:ifc_scope_facts, primary_key: false) do
      add(:tenant_id, :text, primary_key: true)
      add(:group_id, :text, primary_key: true)
      add(:connect_id, :text, primary_key: true)
      add(:scope_id, :text, primary_key: true)
      add(:kind, :text, null: false)
      add(:within_scope_id, :text)
      add(:canonical_scope_id, :text)
      add(:display_name, :text)
      add(:members_complete, :boolean, null: false, default: false)
      add(:revision, :bigint, null: false, default: 1)
      add(:observed_at, :utc_datetime_usec, null: false)
      add(:bot_present, :boolean)
    end

    create table(:ifc_scope_members, primary_key: false) do
      add(:tenant_id, :text, primary_key: true)
      add(:group_id, :text, primary_key: true)
      add(:connect_id, :text, primary_key: true)
      add(:scope_id, :text, primary_key: true)
      add(:member_key, :text, primary_key: true)
      add(:observed_at, :utc_datetime_usec, null: false)
    end

    create table(:ifc_receipts, primary_key: false) do
      add(:tenant_id, :text, primary_key: true)
      add(:group_id, :text, primary_key: true)
      add(:receipt_id, :text, primary_key: true)
      add(:requester_key, :text, null: false)
      add(:source_atoms, {:array, :text}, null: false)
      add(:destination_atoms, {:array, :text}, null: false)
      add(:thread_ref, :text)
      add(:expires_at_ms, :bigint)
      add(:created_at, :utc_datetime_usec, null: false)
    end

    create(index(:ifc_receipts, [:tenant_id, :group_id, :requester_key]))
    create(index(:ifc_receipts, [:expires_at_ms]))
  end
end
