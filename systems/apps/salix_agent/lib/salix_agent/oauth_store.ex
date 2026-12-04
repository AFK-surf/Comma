defmodule SalixAgent.OAuthStore do
  @moduledoc """
  Control-plane read seam for the agent-facing OAuth tools — the Salix port of
  the control-DB lookups willow's OAuth tools perform inline
  (`internal/tools/listoauth.go`: `ListOAuthBindingsForGroup`;
  `internal/tools/request_oauth_auth.go`: `GetAgent` + `tenantOAuthApp` +
  `tc.APIBaseURL`; `internal/oauth/resolver.go`: `GetTenant` →
  `GetTenantOAuthProviderApp`).

  The active implementation is configured with

      Application.put_env(:salix_agent, :oauth_store_mod, Salix.Bindings.AgentOAuthStore)

  (same seam pattern as `SalixAgent.LlmResolver` / `:env_dispatch`). With no
  implementation configured every lookup returns
  `{:error, :oauth_store_not_configured}` and `public_base_url/0` returns
  `nil`; the tools surface that as willow's "oauth authorization is not
  configured for this runtime" error (or an empty credential list for the
  read-only listing, matching willow's empty-group behavior).

  ## Intentional divergences from willow

    * Willow reads the agent row, tenant config, and bindings from the control
      DB directly inside each tool; Salix routes them through this behaviour so
      `salix_agent` stays decoupled from `salix_web`'s control-plane records.
    * `agent_oauth_context/1` collapses willow's `GetAgent` →
      `agent.TenantID` / `agent.GroupID` pair into one call; "agent not
      found" / "agent has no tenant" map to `{:error, term}` returns.
    * `public_base_url/0` replaces willow's `tc.APIBaseURL`
      (`server.api_base_url` config).
  """

  @doc """
  The `(tenant, group_id)` pair the agent's OAuth operations are scoped to —
  willow's `tc.ControlDB.GetAgent(tc.AgentID)` → `TenantID` / `GroupID`.
  """
  @callback agent_oauth_context(agent_id :: String.t()) ::
              {:ok, %{tenant: String.t(), group_id: String.t()}} | {:error, term()}

  @doc """
  The tenant's per-provider OAuth client app (willow's `tenantOAuthApp` /
  `GetTenantOAuthProviderApp`): `%{"client_id" => _, "client_secret" => _}`.
  """
  @callback provider_app(tenant :: String.t(), provider :: String.t()) ::
              {:ok, %{optional(String.t()) => term()}} | {:error, :not_configured | term()}

  @doc """
  The OAuth bindings attached to a group (willow's
  `ListOAuthBindingsForGroup`): string-keyed maps with at least
  `"binding_id"`, `"provider"`, `"alias"`, `"connection_id"`, `"status"`,
  `"enabled"`, `"provider_account_name"`, `"scopes"`.
  """
  @callback bindings_for_group(group_id :: String.t()) ::
              {:ok, [%{optional(String.t()) => term()}]} | {:error, term()}

  @doc """
  The public base URL OAuth redirect URIs are built from (willow's
  `tc.APIBaseURL` / `server.api_base_url`), or nil when not configured.
  """
  @callback public_base_url() :: String.t() | nil

  @doc """
  Delete (disconnect) a group's OAuth binding, best-effort revoking the
  provider token when it was the last reference. Mirrors the dashboard
  disconnect path. `{:error, :not_found}` when no such binding exists for the
  group/tenant.
  """
  @callback delete_binding(tenant :: String.t(), group_id :: String.t(), binding_id :: String.t()) ::
              :ok | {:error, term()}

  @doc "Defines the tenant's own provider `custom.<key>` (`Salix.Control.OAuthApps.put_custom/3`)."
  @callback define_provider(tenant :: String.t(), provider :: String.t(), attrs :: map()) ::
              {:ok, map()} | {:error, term()}

  @doc """
  One poll of a device authorization: `{:ok, record}` with the auth state as it
  now stands, connected when the person confirmed.
  """
  @callback poll_device(record :: map()) :: {:ok, map()} | {:error, term()}

  @doc "A remote MCP connection's access token, refreshed when it expires."
  @callback remote_mcp_token(tenant :: String.t(), connection_id :: String.t()) ::
              {:ok, String.t()} | {:error, term()}

  @doc "The client app of an app source a connection was made with (a member's own bot app)."
  @callback source_app(tenant :: String.t(), provider :: String.t(), source :: map()) ::
              {:ok, map()} | {:error, term()}

  @doc """
  Begins the read-only sign-in of a person of the privacy connect
  `connect_id` (`SalixWeb.OAuthFlow.begin_privacy_device/4`): the link they
  confirm, with the device code to poll.
  """
  @callback begin_privacy_sign_in(
              tenant :: String.t(),
              group_id :: String.t(),
              provider :: String.t(),
              connect_id :: String.t()
            ) :: {:ok, map()} | {:error, term()}

  @doc """
  One poll of a privacy sign-in (`SalixWeb.OAuthFlow.poll_privacy_device/6`):
  `{:ok, completion}` once `open_id` confirmed it, `:pending`, `:slow_down`,
  or `{:error, reason}`.
  """
  @callback poll_privacy_sign_in(
              tenant :: String.t(),
              group_id :: String.t(),
              provider :: String.t(),
              connect_id :: String.t(),
              open_id :: String.t(),
              device_code :: String.t()
            ) :: {:ok, map()} | :pending | :slow_down | {:error, term()}

  @doc """
  The read-only sign-in of the person `open_id` of a privacy connect, read by
  its fixed id: `{:ok, binding}`, `:none`, or `{:error, reason}`.
  """
  @callback privacy_sign_in(
              group_id :: String.t(),
              provider :: String.t(),
              connect_id :: String.t(),
              open_id :: String.t()
            ) :: {:ok, map()} | :none | {:error, term()}

  @doc """
  One OAuth binding of a Group by its id, as `bindings_for_group/1` details
  it: `{:ok, binding}`, `:none`, or `{:error, reason}`. Lists nothing.
  """
  @callback binding(group_id :: String.t(), binding_id :: String.t()) ::
              {:ok, map()} | :none | {:error, term()}

  @doc "Whether the tenant has its own app for `provider`, not the deployment's default."
  @callback own_provider_app?(tenant :: String.t(), provider :: String.t()) :: boolean()

  @doc """
  Waits until the capability request `request` is no longer pending, at most `wait_ms`.
  Returns the request as it stands.
  """
  @callback await_request(request :: map(), wait_ms :: non_neg_integer()) ::
              {:ok, map()} | {:error, term()}

  @doc "The id of a Conversation's latest Message, or nil."
  @callback latest_message(group_id :: String.t(), conversation_id :: String.t()) ::
              String.t() | nil

  @optional_callbacks latest_message: 2,
                      begin_privacy_sign_in: 4,
                      poll_privacy_sign_in: 6,
                      privacy_sign_in: 4,
                      binding: 2,
                      source_app: 3,
                      define_provider: 3,
                      poll_device: 1,
                      remote_mcp_token: 2,
                      own_provider_app?: 2,
                      await_request: 2

  @doc "The configured implementation module, or nil."
  @spec impl() :: module() | nil
  def impl, do: SystemsRuntime.get_env(:salix_agent, :oauth_store_mod)

  @spec agent_oauth_context(String.t()) ::
          {:ok, %{tenant: String.t(), group_id: String.t()}} | {:error, term()}
  def agent_oauth_context(agent_id) do
    case impl() do
      nil -> {:error, :oauth_store_not_configured}
      mod -> mod.agent_oauth_context(agent_id)
    end
  end

  @spec provider_app(String.t(), String.t()) ::
          {:ok, %{optional(String.t()) => term()}} | {:error, term()}
  def provider_app(tenant, provider) do
    case impl() do
      nil -> {:error, :oauth_store_not_configured}
      mod -> mod.provider_app(tenant, provider)
    end
  end

  @spec bindings_for_group(String.t()) ::
          {:ok, [%{optional(String.t()) => term()}]} | {:error, term()}
  def bindings_for_group(group_id) do
    case impl() do
      nil -> {:error, :oauth_store_not_configured}
      mod -> mod.bindings_for_group(group_id)
    end
  end

  def source_app(tenant, provider, source) do
    mod = impl()

    if mod && function_exported?(mod, :source_app, 3),
      do: mod.source_app(tenant, provider, source),
      else: {:error, "provider app for #{provider} is not configured"}
  end

  def begin_privacy_sign_in(tenant, group_id, provider, connect_id),
    do: optional(:begin_privacy_sign_in, [tenant, group_id, provider, connect_id])

  def poll_privacy_sign_in(tenant, group_id, provider, connect_id, open_id, device_code),
    do:
      optional(:poll_privacy_sign_in, [
        tenant,
        group_id,
        provider,
        connect_id,
        open_id,
        device_code
      ])

  def binding(group_id, binding_id), do: optional(:binding, [group_id, binding_id])

  def privacy_sign_in(group_id, provider, connect_id, open_id),
    do: optional(:privacy_sign_in, [group_id, provider, connect_id, open_id])

  defp optional(name, args) do
    mod = impl()

    if mod && SystemsRuntime.Proc.ensure_loaded?(mod) &&
         function_exported?(mod, name, length(args)),
       do: apply(mod, name, args),
       else: {:error, :oauth_store_not_configured}
  end

  def define_provider(tenant, provider, attrs),
    do: impl().define_provider(tenant, provider, attrs)

  def poll_device(record), do: impl().poll_device(record)

  def own_provider_app?(tenant, provider), do: impl().own_provider_app?(tenant, provider)

  def latest_message(group_id, conversation_id) do
    mod = impl()

    if function_exported?(mod, :latest_message, 2),
      do: mod.latest_message(group_id, conversation_id)
  end

  def await_request(request, wait_ms), do: impl().await_request(request, wait_ms)

  def remote_mcp_token(tenant, connection_id), do: impl().remote_mcp_token(tenant, connection_id)

  @spec public_base_url() :: String.t() | nil
  def public_base_url do
    case impl() do
      nil -> nil
      mod -> mod.public_base_url()
    end
  end

  @spec delete_binding(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def delete_binding(tenant, group_id, binding_id) do
    case impl() do
      nil -> {:error, :oauth_store_not_configured}
      mod -> mod.delete_binding(tenant, group_id, binding_id)
    end
  end
end
