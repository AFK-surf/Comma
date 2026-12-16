defmodule Comma.Repo.Migrations.AddIssuerToOauthIdpRequestsAndCodes do
  use Ecto.Migration

  # The OAuth IdP serves several allowlisted issuer origins. A stashed
  # authorize request and an authorization code are bound to the issuer they
  # were created at; `NULL` (rows created before this column) is the primary
  # issuer.
  def change do
    alter table(:comma_oauth_authorize_requests) do
      add(:issuer, :text)
    end

    alter table(:oauth_tokens) do
      add(:issuer, :text)
    end
  end
end
