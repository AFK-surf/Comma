defmodule SalixStore.OAuth.Adapters.Lark do
  @moduledoc """
  Lark (`open.larksuite.com`) user sign-in: OAuth 2.0 with PKCE and refresh
  through Lark's `/authen/v2/oauth/token`. Delegates shared logic to
  `SalixStore.OAuth.Adapters.LarkSuite` and scope definitions to
  `SalixStore.OAuth.LarkSuite.ScopeCatalog`.
  """
  @behaviour SalixStore.OAuth.Adapter

  alias SalixStore.OAuth.Adapters.LarkSuite

  @region %{
    provider: "lark",
    default_env_var: "LARK_USER_ACCESS_TOKEN",
    authorize_url: "https://accounts.larksuite.com/open-apis/authen/v1/authorize",
    api_base: "https://open.larksuite.com/open-apis",
    api_host: "open.larksuite.com"
  }

  @doc "The frozen baseline user scopes a sign-in asks for."
  @spec default_scopes() :: [String.t()]
  def default_scopes, do: LarkSuite.default_scopes()

  @doc "The desired default user scopes when live app-scope negotiation is active."
  @spec desired_default_scopes() :: [String.t()]
  def desired_default_scopes, do: LarkSuite.desired_default_scopes()

  @doc "The user scopes requested on demand beyond the default sign-in."
  @spec on_demand_scopes() :: %{String.t() => [String.t()]}
  def on_demand_scopes, do: LarkSuite.on_demand_scopes()

  @impl true
  def default_env_var, do: @region.default_env_var

  @impl true
  def authorization_url(app, req), do: LarkSuite.authorization_url(@region, app, req)

  @impl true
  def exchange_code(app, ctx, code), do: LarkSuite.exchange_code(@region, app, ctx, code)

  @impl true
  def refresh(app, conn), do: LarkSuite.refresh(@region, app, conn)

  @impl true
  def revoke(app, conn), do: LarkSuite.revoke(app, conn)

  @impl true
  def validate_credential_value(value, scopes),
    do: LarkSuite.validate_credential_value(@region, value, scopes)

  @impl true
  def resolve_credential_value(conn, value),
    do: LarkSuite.resolve_credential_value(@region, conn, value)

  @impl true
  def credential_host_allowed?(host), do: LarkSuite.credential_host_allowed?(@region, host)

  @impl true
  def token_refused?(host, status, body),
    do: LarkSuite.token_refused?(@region, host, status, body)

  def token_expired?(host, status, body),
    do: LarkSuite.token_expired?(@region, host, status, body)
end
