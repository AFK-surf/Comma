defmodule SalixStore.Repo.Migrations.AddDashboardNameToIMChatPresence do
  use Ecto.Migration

  def change do
    alter table(:im_chat_presence) do
      add(:dashboard_name, :text)
      add(:dashboard_name_verified_at, :utc_datetime_usec)
    end
  end
end
