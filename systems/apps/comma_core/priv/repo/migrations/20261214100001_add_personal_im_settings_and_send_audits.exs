defmodule Comma.Repo.Migrations.AddPersonalImSettingsAndSendAudits do
  use Ecto.Migration

  def change do
    alter table(:comma_workspaces) do
      add(:personal_im_settings, :map, default: %{}, null: false)
    end

    create table(:comma_personal_im_send_audits, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:tenant_id, :string, null: false)
      add(:workspace_id, :string, null: false)
      add(:group_id, :string, null: false)
      add(:org_id, :string)
      add(:actor_user_id, :string, null: false)
      add(:sender_open_id, :string)
      add(:provider, :string, null: false)
      add(:target_type, :string, null: false)
      add(:target_id, :string, null: false)
      add(:reply_to_message_id, :string)
      add(:content_sha256, :string, null: false)
      add(:attribution_applied, :boolean, default: false, null: false)
      add(:approval_mode, :string, null: false)
      add(:request_id, :string)
      add(:status, :string, null: false)
      add(:provider_message_id, :string)
      add(:error_code, :string)
      add(:inserted_at, :utc_datetime_usec, null: false)
    end

    create(index(:comma_personal_im_send_audits, [:group_id, :inserted_at]))
    create(index(:comma_personal_im_send_audits, [:request_id]))
  end
end
