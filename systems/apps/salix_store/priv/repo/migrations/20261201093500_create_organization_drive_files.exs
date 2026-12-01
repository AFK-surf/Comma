defmodule SalixStore.Repo.Migrations.CreateOrganizationDriveFiles do
  use Ecto.Migration

  def change do
    create table(:organization_drive_files, primary_key: false) do
      add(:tenant_id, :text, primary_key: true, null: false)
      add(:path, :text, collation: "C", primary_key: true, null: false)
      add(:etag, :text, null: false)
      add(:blob_ref, :map, null: false)
      add(:updated_at, :utc_datetime_usec, null: false)
    end
  end
end
