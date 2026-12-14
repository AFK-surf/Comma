defmodule BridgeForTeams.Repo.Migrations.AddMemberImPolicyToOrganizations do
  use Ecto.Migration

  def change do
    alter table(:organizations) do
      add(:require_directory_email_match, :boolean, default: false, null: false)
      add(:personal_im_attribution_suffix, :boolean, default: false, null: false)
    end
  end
end
