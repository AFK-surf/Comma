defmodule Comma.Repo.Migrations.CreateUserDesktopFlags do
  use Ecto.Migration

  def change do
    create table(:comma_user_desktop_flags, primary_key: false) do
      add(:user_id, references(:comma_users, type: :string, on_delete: :delete_all),
        primary_key: true
      )

      add(:proactivity_enabled, :boolean, null: false, default: false)
      add(:point_to_ask_enabled, :boolean, null: false, default: false)
      add(:updated_at, :utc_datetime_usec, null: false)
    end
  end
end
