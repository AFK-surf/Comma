defmodule SalixStore.Repo.Migrations.CreateIMChatPresence do
  use Ecto.Migration

  def change do
    create table(:im_chat_presence, primary_key: false) do
      add(:tenant_id, :text, primary_key: true)
      add(:connect_id, :text, primary_key: true)
      add(:installation_generation, :text, primary_key: true)
      add(:chat_id, :text, primary_key: true)
      add(:group_id, :text, null: false)
      add(:provider, :text, null: false)
      add(:dedupe_key, :text, null: false)
      add(:dedupe_scope, :text, null: false)
      add(:name, :text)
      add(:present, :boolean, null: false, default: true)
      add(:left_at, :utc_datetime_usec)
      add(:observed_boundary, :text, null: false)
      add(:boundary_basis, :text, null: false)
      add(:verified_at, :utc_datetime_usec)
      add(:observed_at, :utc_datetime_usec, null: false)
      add(:last_event_ts, :bigint)
      add(:revision, :bigint, null: false, default: 1)

      timestamps(type: :utc_datetime_usec)
    end

    create(
      constraint(:im_chat_presence, :im_chat_presence_boundary_valid,
        check: "observed_boundary IN ('internal', 'external', 'unknown')"
      )
    )

    create(
      constraint(:im_chat_presence, :im_chat_presence_dedupe_scope_valid,
        check: "dedupe_scope IN ('global', 'provider_tenant', 'bot')"
      )
    )

    create(index(:im_chat_presence, [:tenant_id, :group_id], where: "present"))
    create(index(:im_chat_presence, [:tenant_id, :dedupe_key], where: "present"))

    create(
      index(:im_chat_presence, [:connect_id, :installation_generation, :verified_at],
        name: :im_chat_presence_active_verification_index,
        where: "present"
      )
    )

    create table(:im_chat_presence_connects, primary_key: false) do
      add(:connect_id, :text, primary_key: true)
      add(:tenant_id, :text, null: false)
      add(:group_id, :text, null: false)
      add(:provider, :text, null: false)
      add(:installation_generation, :text, null: false)
      add(:due_at, :utc_datetime_usec, null: false)
      add(:leased_until, :utc_datetime_usec)
      add(:cursor, :text)
      add(:pass_started_at, :utc_datetime_usec)
      add(:last_complete_at, :utc_datetime_usec)
      add(:last_complete_started_at, :utc_datetime_usec)
      add(:config_version, :integer, null: false, default: 0)
      add(:org_boundary_trusted, :boolean)
      add(:last_error, :text)
      add(:completeness, :text, null: false)

      timestamps(type: :utc_datetime_usec)
    end

    create(
      constraint(:im_chat_presence_connects, :im_chat_presence_completeness_valid,
        check: "completeness IN ('complete', 'observed_only')"
      )
    )

    create(
      index(:im_chat_presence_connects, [:due_at, :connect_id],
        where: "completeness = 'complete'"
      )
    )
  end
end
