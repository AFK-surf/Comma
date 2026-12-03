defmodule Comma.Repo.Migrations.CreateCommaPersonalMeetingSettings do
  use Ecto.Migration

  def change do
    create table(:comma_personal_meeting_settings, primary_key: false) do
      add(:workspace_id, references(:comma_workspaces, type: :text, on_delete: :delete_all),
        primary_key: true
      )

      add(:user_id, references(:comma_users, type: :text, on_delete: :delete_all), null: false)
      add(:enabled, :boolean, null: false, default: false)
      add(:bot_name, :text)
      add(:caption_language, :text, null: false, default: "auto")
      add(:calendar_autojoin_mode, :text, null: false, default: "off")
      add(:prefer_local_when_desktop_active, :boolean, null: false, default: true)
      add(:retain_audio, :boolean, null: false, default: true)
      add(:revision, :bigint, null: false, default: 1)
      timestamps(type: :utc_datetime_usec)
    end

    create(index(:comma_personal_meeting_settings, [:user_id]))
  end
end
