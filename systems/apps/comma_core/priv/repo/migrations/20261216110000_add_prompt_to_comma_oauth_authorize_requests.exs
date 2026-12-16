defmodule Comma.Repo.Migrations.AddPromptToCommaOauthAuthorizeRequests do
  use Ecto.Migration

  # The hosted IdP login (CommaWeb.OauthIdpLogin) records the stashed request's
  # prompt and which login session satisfied it; resume checks both atomically.
  def change do
    alter table(:comma_oauth_authorize_requests) do
      add(:prompt, :text)
      add(:authenticated_session_id, :text)
      add(:authenticated_kind, :text)
    end
  end
end
