defmodule Salix.Bindings.OAuthAppSourceCredentialsTest do
  @moduledoc """
  A Feishu or Lark sign-in made with an app source (`app_source` on the
  connection: the organization's own app, or a member's own bot app made by
  their scan) keeps using that app after the sign-in. A command's
  `credential_env` `client_id` (`SalixAgent.OAuthCredentials`) names it, and
  the MCP gateway (`Salix.Bindings.MCPCredentials`) refreshes an expired
  token with it, never with the deployment's default app. The provider's
  token endpoint is a local Bandit listener wired in through
  `:oauth_endpoint_overrides`.
  """
  use SystemsClock.Case, async: false

  alias Salix.Bindings.MCPCredentials
  alias Salix.Control.{OAuthApps, OAuthBindings}
  alias SalixAgent.OAuthCredentials
  alias SalixStore.{CasRecord, Ids, Keys}

  defmodule TokenEndpoint do
    @moduledoc "Answers every token request with a new token and records its client."
    @behaviour Plug
    import Plug.Conn

    def child_spec(_opts),
      do: %{id: __MODULE__, start: {Agent, :start_link, [fn -> [] end, [name: __MODULE__]]}}

    def clients, do: Agent.get(__MODULE__, &Enum.reverse/1)

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      body = Jason.decode!(raw)
      Agent.update(__MODULE__, &[{body["client_id"], body["client_secret"]} | &1])

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        200,
        Jason.encode!(%{
          "code" => 0,
          "access_token" => "refreshed-by-" <> body["client_id"],
          "refresh_token" => "next-refresh",
          "expires_in" => 7200
        })
      )
    end
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_overrides = SystemsRuntime.get_env(:salix_store, :oauth_endpoint_overrides)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()
    start_supervised!(TokenEndpoint)

    bandit =
      start_supervised!(
        {Bandit,
         plug: TokenEndpoint,
         scheme: :http,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    token_url = "http://127.0.0.1:#{port}/token"

    SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, %{
      "feishu" => %{"token_url" => token_url},
      "lark" => %{"token_url" => token_url}
    })

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev_backend)

      if prev_overrides,
        do: SystemsRuntime.put_env(:salix_store, :oauth_endpoint_overrides, prev_overrides),
        else: SystemsRuntime.delete_env(:salix_store, :oauth_endpoint_overrides)

      for provider <- ~w(feishu lark), do: OAuthApps.delete_default(provider)
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "router",
        group_id: group_id
      })

    SalixAgent.TestSupport.create_control_group!(group_id, %{
      "router_agent_id" => router["agent_id"]
    })

    # The deployment's default app and the organization's own app differ.
    for provider <- ~w(feishu lark) do
      {:ok, _} =
        OAuthApps.put_default(provider, %{
          "client_id" => "cli_default",
          "client_secret" => "default-secret"
        })

      {:ok, _} =
        OAuthApps.put(tenant_id, provider, %{
          "client_id" => "cli_org",
          "client_secret" => "org-secret"
        })
    end

    %{tenant_id: tenant_id, group_id: group_id, router_id: router["agent_id"]}
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    test "#{provider}: client_id is the app the sign-in was made with", ctx do
      provider = @provider
      bot = bot_connect!(ctx, provider)

      grant!(ctx, provider, "org", %{"kind" => "tenant_oauth_app"})

      grant!(ctx, provider, "bot", %{
        "kind" => "lark_im_connect",
        "group_id" => ctx.group_id,
        "connect_id" => bot
      })

      grant!(ctx, provider, "plain", nil)

      assert {:ok, %{"ORG" => "cli_org", "BOT" => "cli_bot", "PLAIN" => "cli_org"}} =
               OAuthCredentials.resolve(ctx.router_id, [
                 client_id(provider, "ORG", "org"),
                 client_id(provider, "BOT", "bot"),
                 client_id(provider, "PLAIN", "plain")
               ])
    end

    test "#{provider}: the MCP gateway refreshes an organization-app sign-in with the organization's app",
         ctx do
      provider = @provider
      grant!(ctx, provider, "org", %{"kind" => "tenant_oauth_app"}, expired: true)

      assert {:ok, %{"T" => "refreshed-by-cli_org"}} = mcp(ctx, provider, "org")
      assert TokenEndpoint.clients() == [{"cli_org", "org-secret"}]

      # Without the organization's app the refresh fails closed: never the
      # deployment's default app.
      :ok = OAuthApps.delete(ctx.tenant_id, provider)
      grant!(ctx, provider, "org", %{"kind" => "tenant_oauth_app"}, expired: true)

      assert {:error, {:missing_oauth, _message}} = mcp(ctx, provider, "org")
      assert TokenEndpoint.clients() == [{"cli_org", "org-secret"}]
    end
  end

  # A member's own bot app on the Group, made by their scan.
  defp bot_connect!(ctx, provider) do
    connect_id = provider <> "-bot"

    {:ok, _} =
      CasRecord.create(Keys.ctl_im_connect(ctx.group_id, connect_id), %{
        "tenant_id" => ctx.tenant_id,
        "group_id" => ctx.group_id,
        "connect_id" => connect_id,
        "provider" => provider,
        "status" => "connected",
        "events" => "socket",
        "app_id" => "cli_bot",
        "app_secret" => "bot-secret",
        "owner_only" => true,
        "owner_open_id" => "ou_member"
      })

    connect_id
  end

  defp grant!(ctx, provider, name, source, opts \\ []) do
    connection_id = "conn-#{name}-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    now = SystemsClock.system_time(:millisecond)
    expires_at = if opts[:expired], do: now - 1_000, else: now + 86_400_000

    :ok =
      SalixStore.OAuth.put(connection_id, %{
        "connection_id" => connection_id,
        "tenant" => ctx.tenant_id,
        "provider" => provider,
        "app_source" => source,
        "access_token" => "token-#{name}",
        "refresh_token" => "refresh-#{name}",
        "expires_at" => expires_at,
        "provider_account_id" => "ou_#{name}",
        "provider_account_name" => name,
        "status" => "active"
      })

    {:ok, _binding, _previous} =
      OAuthBindings.put(
        ctx.tenant_id,
        ctx.group_id,
        provider,
        "#{provider}-#{name}",
        connection_id
      )
  end

  defp client_id(provider, env_var, name),
    do: %{
      "env_var" => env_var,
      "provider" => provider,
      "alias" => "#{provider}-#{name}",
      "value" => "client_id"
    }

  defp mcp(ctx, provider, name) do
    MCPCredentials.resolve(%{
      "group_id" => ctx.group_id,
      "tenant_id" => ctx.tenant_id,
      "oauth_binding_refs" => %{"T" => "#{provider}/#{provider}-#{name}"}
    })
  end
end
