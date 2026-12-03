defmodule Comma.Repo.Migrations.AllowNullLoginIdentityOnRevokedSessions do
  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout TO '5s'")

    drop(constraint(:comma_auth_sessions, :comma_auth_sessions_ssh_identity_required))

    create(
      constraint(:comma_auth_sessions, :comma_auth_sessions_ssh_identity_required,
        check:
          "auth_method != 'ssh_public_key' OR revoked_at IS NOT NULL OR login_identity_id IS NOT NULL"
      )
    )

    drop(constraint(:comma_auth_sessions, :comma_auth_sessions_apple_identity_required))

    create(
      constraint(:comma_auth_sessions, :comma_auth_sessions_apple_identity_required,
        check: "auth_method != 'apple' OR revoked_at IS NOT NULL OR login_identity_id IS NOT NULL"
      )
    )
  end

  def down do
    execute("SET LOCAL lock_timeout TO '5s'")

    drop(constraint(:comma_auth_sessions, :comma_auth_sessions_ssh_identity_required))

    create(
      constraint(:comma_auth_sessions, :comma_auth_sessions_ssh_identity_required,
        check: "auth_method != 'ssh_public_key' OR login_identity_id IS NOT NULL"
      )
    )

    drop(constraint(:comma_auth_sessions, :comma_auth_sessions_apple_identity_required))

    create(
      constraint(:comma_auth_sessions, :comma_auth_sessions_apple_identity_required,
        check: "auth_method != 'apple' OR login_identity_id IS NOT NULL"
      )
    )
  end
end
