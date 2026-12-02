defmodule SalixStore.Repo.Migrations.OrderIMPresenceEvents do
  use Ecto.Migration

  def change do
    execute("SET LOCAL lock_timeout TO '5s'", "SET LOCAL lock_timeout TO '5s'")

    alter table(:im_chat_presence) do
      add(:last_event_sequence, :bigint)
    end
  end
end
