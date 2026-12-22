defmodule Comma.Repo.Migrations.CreateCommaRestrictedEmailDomains do
  use Ecto.Migration

  # Domains that matched a feature-based restriction (e.g. Cloudflare Email Routing
  # or a shared disposable-email MX host) are persisted here so they remain
  # restricted even if their MX records later change or the domain is reused.
  def change do
    create_if_not_exists table(:comma_restricted_email_domains, primary_key: false) do
      add(:domain, :text, primary_key: true)
      add(:reason, :text, null: false)
      add(:restricted_at, :utc_datetime_usec, null: false)
    end
  end
end
