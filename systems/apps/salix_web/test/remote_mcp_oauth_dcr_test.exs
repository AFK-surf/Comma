defmodule Salix.Control.RemoteMCPOAuthDCRTest do
  @moduledoc """
  Remote MCP dynamic client registration identifies the app as "Salix" and keeps
  pre-existing legacy client registrations readable so existing connections and
  in-flight callbacks continue to refresh, exchange, and revoke with their
  original client_id.
  """
  use SystemsClock.Case, async: false

  alias Salix.Control.{Groups, OAuthBindings, RemoteMCPOAuth, Store, Tenants}
  alias SalixMCP.Store, as: MCPStore
  alias SalixStore.{Keys, OAuth}
  alias SalixStore.OAuth.AuthState

  defmodule MockOAuthMCP do
    @moduledoc false
    use GenServer

    def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok)
    def base_url(pid), do: GenServer.call(pid, :base_url)
    def registrations(pid), do: GenServer.call(pid, :registrations)
    def token_requests(pid), do: GenServer.call(pid, :token_requests)
    def revocations(pid), do: GenServer.call(pid, :revocations)
    def init_client_infos(pid), do: GenServer.call(pid, :init_client_infos)

    @impl true
    def init(:ok) do
      {:ok, bandit} =
        Bandit.start_link(
          plug: {__MODULE__.Plug, SystemsRuntime.Proc.self()},
          port: 0,
          ip: {127, 0, 0, 1},
          startup_log: false,
          thousand_island_options: [num_acceptors: 2]
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)

      {:ok,
       %{
         port: port,
         reg_seq: 0,
         registrations: [],
         token_requests: [],
         revocations: [],
         init_client_infos: []
       }}
    end

    @impl true
    def handle_call(:base_url, _from, state),
      do: {:reply, "http://127.0.0.1:#{state.port}", state}

    def handle_call(:registrations, _from, state),
      do: {:reply, Enum.reverse(state.registrations), state}

    def handle_call(:token_requests, _from, state),
      do: {:reply, Enum.reverse(state.token_requests), state}

    def handle_call(:revocations, _from, state),
      do: {:reply, Enum.reverse(state.revocations), state}

    def handle_call(:init_client_infos, _from, state),
      do: {:reply, Enum.reverse(state.init_client_infos), state}

    def handle_call({:record_init, client_info}, _from, state) do
      {:reply, :ok, %{state | init_client_infos: [client_info | state.init_client_infos]}}
    end

    def handle_call({:register, body}, _from, state) do
      seq = state.reg_seq + 1
      client_id = "salix-dcr-client-#{seq}"

      entry = %{
        client_id: client_id,
        client_name: body["client_name"],
        redirect_uris: body["redirect_uris"]
      }

      {:reply, client_id, %{state | reg_seq: seq, registrations: [entry | state.registrations]}}
    end

    def handle_call({:token, form}, _from, state) do
      {:reply, :ok, %{state | token_requests: [form | state.token_requests]}}
    end

    def handle_call({:revoke, form}, _from, state) do
      {:reply, :ok, %{state | revocations: [form | state.revocations]}}
    end

    defmodule Plug do
      @moduledoc false
      @behaviour Elixir.Plug
      import Elixir.Plug.Conn

      @impl true
      def init(owner), do: owner

      @impl true
      def call(conn, owner) do
        base = MockOAuthMCP.base_url(owner)

        case {conn.method, conn.request_path} do
          {"POST", "/mcp"} ->
            {:ok, raw, conn} = read_body(conn)
            request = Jason.decode!(raw)
            authorization = conn |> get_req_header("authorization") |> List.first()

            if is_binary(authorization) and
                 String.starts_with?(authorization, "Bearer access-for-") do
              case request do
                %{"id" => id, "method" => "initialize"} ->
                  json(conn, %{
                    "jsonrpc" => "2.0",
                    "id" => id,
                    "result" => %{
                      "protocolVersion" => "2025-06-18",
                      "capabilities" => %{"tools" => %{}},
                      "serverInfo" => %{"name" => "PostHog Test MCP", "version" => "1.0.0"}
                    }
                  })

                %{"id" => id, "method" => "tools/list"} ->
                  json(conn, %{"jsonrpc" => "2.0", "id" => id, "result" => %{"tools" => []}})

                _ ->
                  send_resp(conn, 202, "")
              end
            else
              with %{"method" => "initialize", "params" => %{"clientInfo" => info}} <- request do
                GenServer.call(owner, {:record_init, info})
              end

              challenge =
                ~s(Bearer resource_metadata="#{base}/.well-known/oauth-protected-resource")

              conn
              |> put_resp_header("www-authenticate", challenge)
              |> send_resp(401, "unauthorized")
            end

          {"GET", "/.well-known/oauth-protected-resource"} ->
            json(conn, %{
              "resource" => base <> "/mcp",
              "authorization_servers" => [base]
            })

          {"GET", "/.well-known/oauth-authorization-server"} ->
            json(conn, %{
              "issuer" => base,
              "authorization_endpoint" => base <> "/oauth/authorize",
              "token_endpoint" => base <> "/oauth/token",
              "registration_endpoint" => base <> "/oauth/register",
              "revocation_endpoint" => base <> "/oauth/revoke",
              "token_endpoint_auth_methods_supported" => ["none"]
            })

          {"POST", "/oauth/register"} ->
            {:ok, raw, conn} = read_body(conn)
            body = Jason.decode!(raw)
            client_id = GenServer.call(owner, {:register, body})

            json(conn, %{
              "client_id" => client_id,
              "token_endpoint_auth_method" => "none",
              "redirect_uris" => body["redirect_uris"]
            })

          {"POST", "/oauth/token"} ->
            {:ok, raw, conn} = read_body(conn)
            form = URI.decode_query(raw)
            GenServer.call(owner, {:token, form})
            client_id = form["client_id"]

            json(conn, %{
              "access_token" => "access-for-" <> client_id,
              "refresh_token" => "refresh-for-" <> client_id,
              "token_type" => "Bearer",
              "expires_in" => 3600
            })

          {"POST", "/oauth/revoke"} ->
            {:ok, raw, conn} = read_body(conn)
            form = URI.decode_query(raw)
            GenServer.call(owner, {:revoke, form})
            send_resp(conn, 200, "{}")

          _ ->
            send_resp(conn, 404, "not found")
        end
      end

      defp json(conn, body) do
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, Jason.encode!(body))
      end
    end
  end

  setup do
    keys = [
      {:salix_store, :s3_backend},
      {:salix_mcp, :allow_private_http_targets},
      {:salix_web, :local_oauth_mock}
    ]

    previous = for {app, key} <- keys, do: {app, key, SystemsRuntime.get_env(app, key)}

    on_exit(fn ->
      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_mcp, :allow_private_http_targets, true)
    SystemsRuntime.put_env(:salix_web, :local_oauth_mock, false)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      SalixStore.S3.Fake.reset()
    else
      start_supervised!(SalixStore.S3.Fake)
    end

    mock = start_supervised!(MockOAuthMCP)
    base = MockOAuthMCP.base_url(mock)

    {:ok, tenant} = Tenants.create(%{"name" => "Remote MCP DCR Test"})
    {:ok, group} = Groups.create(%{"name" => "Default"}, tenant["tenant_id"])

    {:ok, definition} =
      MCPStore.create_definition(%{
        "tenant_id" => tenant["tenant_id"],
        "name" => "PostHog Test",
        "url" => base <> "/mcp",
        "transport" => "streamable-http",
        "supports_server" => true
      })

    target_ref =
      definition
      |> get_in(["server_metadata", "remotes"])
      |> List.wrap()
      |> Enum.map(& &1["target_ref"])
      |> Enum.find(&is_binary/1)

    {:ok, binding} =
      MCPStore.create_binding(tenant["tenant_id"], group["group_id"], %{
        "mcp_id" => definition["mcp_id"],
        "alias" => "posthog",
        "target_ref" => target_ref,
        "placement" => "server"
      })

    %{
      mock: mock,
      base: base,
      tenant_id: tenant["tenant_id"],
      group_id: group["group_id"],
      definition: definition,
      binding: binding
    }
  end

  test "registers dynamic OAuth client as Salix, identifies MCP clientInfo as Salix, and reuses registration",
       ctx do
    assert {:ok, first} =
             RemoteMCPOAuth.start_authorization(
               ctx.tenant_id,
               ctx.group_id,
               ctx.binding["binding_id"]
             )

    assert [%{client_id: "salix-dcr-client-1", client_name: "Salix"}] =
             MockOAuthMCP.registrations(ctx.mock)
             |> Enum.map(&Map.take(&1, [:client_id, :client_name]))

    assert [%{"name" => "Salix"}] =
             MockOAuthMCP.init_client_infos(ctx.mock)
             |> Enum.map(&Map.take(&1, ["name"]))

    assert first["authorization_url"] =~ "client_id=salix-dcr-client-1"

    assert {:ok, second} =
             RemoteMCPOAuth.start_authorization(
               ctx.tenant_id,
               ctx.group_id,
               ctx.binding["binding_id"]
             )

    assert second["authorization_url"] =~ "client_id=salix-dcr-client-1"
    assert length(MockOAuthMCP.registrations(ctx.mock)) == 1

    assert {:page, 200, _html} =
             RemoteMCPOAuth.handle_callback(%{"state" => second["state"], "code" => "code-1"})

    assert [
             %{
               "grant_type" => "authorization_code",
               "client_id" => "salix-dcr-client-1",
               "code" => "code-1"
             }
           ] =
             MockOAuthMCP.token_requests(ctx.mock)
             |> Enum.map(&Map.take(&1, ["grant_type", "client_id", "code"]))
  end

  test "re-registers as Salix for tenants with a legacy registration without breaking legacy refresh, revoke, or in-flight callback",
       ctx do
    assert {:ok, _binding, identity} =
             RemoteMCPOAuth.discover(ctx.tenant_id, ctx.group_id, ctx.binding["binding_id"])

    provider_key = identity["provider_key"]
    legacy_hash = String.trim_leading(provider_key, "mcp_")
    legacy_reg_id = "mcpreg-" <> legacy_hash

    {:ok, _} =
      Store.upsert_record(
        Keys.ctl_oauth_remote_mcp_client_registration(ctx.tenant_id, provider_key),
        %{
          "client_registration_id" => legacy_reg_id,
          "provider_kind" => "remote_mcp",
          "provider_key" => provider_key,
          "tenant_id" => ctx.tenant_id,
          "client_source" => "dynamic",
          "client_id" => "legacy-salix-client",
          "client_secret" => "",
          "token_endpoint_auth_method" => "none",
          "redirect_uris" => [
            String.trim_trailing(SalixWeb.Application.public_base_url(), "/") <>
              "/v1/oauth/mcp/callback"
          ],
          "created_at" => Store.now(),
          "updated_at" => Store.now()
        },
        & &1
      )

    legacy_conn_id = "conn-legacy-1"

    :ok =
      OAuth.put(legacy_conn_id, %{
        "connection_id" => legacy_conn_id,
        "tenant" => ctx.tenant_id,
        "provider" => "remote_mcp",
        "provider_kind" => "remote_mcp",
        "provider_key" => provider_key,
        "access_token" => "legacy-expired-access",
        "refresh_token" => "legacy-refresh-token",
        "expires_at" => SystemsClock.system_time(:millisecond) - 10_000,
        "status" => "active",
        "metadata" => %{
          "client_registration_id" => legacy_reg_id,
          "client_source" => "dynamic",
          "token_endpoint" => ctx.base <> "/oauth/token",
          "revocation_endpoint" => ctx.base <> "/oauth/revoke"
        }
      })

    {:ok, legacy_oauth_binding, _prev} =
      OAuthBindings.put_remote_mcp(
        ctx.tenant_id,
        ctx.group_id,
        provider_key,
        "posthog",
        legacy_conn_id,
        %{
          "mcp_definition_id" => ctx.definition["mcp_id"],
          "mcp_binding_id" => ctx.binding["binding_id"],
          "resource_server_url" => ctx.base <> "/mcp"
        }
      )

    {:ok, _} =
      MCPStore.set_remote_oauth_binding(
        ctx.tenant_id,
        ctx.group_id,
        ctx.binding["binding_id"],
        legacy_oauth_binding["binding_id"]
      )

    # A new authorization in the same tenant registers a fresh "Salix" client.
    assert {:ok, new_auth} =
             RemoteMCPOAuth.start_authorization(
               ctx.tenant_id,
               ctx.group_id,
               ctx.binding["binding_id"]
             )

    assert [%{client_id: "salix-dcr-client-1", client_name: "Salix"}] =
             MockOAuthMCP.registrations(ctx.mock)
             |> Enum.map(&Map.take(&1, [:client_id, :client_name]))

    assert new_auth["authorization_url"] =~ "client_id=salix-dcr-client-1"

    # Existing legacy connection still refreshes with its original legacy client_id.
    assert {:ok, "access-for-legacy-salix-client"} =
             RemoteMCPOAuth.connection_token(ctx.tenant_id, legacy_conn_id)

    assert Enum.any?(MockOAuthMCP.token_requests(ctx.mock), fn req ->
             req["grant_type"] == "refresh_token" and
               req["client_id"] == "legacy-salix-client" and
               req["refresh_token"] == "legacy-refresh-token"
           end)

    # An in-flight legacy auth state (no client_registration_key) still finishes with legacy client_id.
    {:ok, current_binding, _def, _conn} =
      MCPStore.get_binding_with_definition(ctx.tenant_id, ctx.group_id, ctx.binding["binding_id"])

    :ok =
      AuthState.create(%{
        "state" => "legacy-inflight-state",
        "tenant" => ctx.tenant_id,
        "group_id" => ctx.group_id,
        "provider" => "mcp",
        "provider_kind" => "remote_mcp",
        "provider_key" => provider_key,
        "alias" => "posthog",
        "scopes" => [],
        "code_verifier" => "v",
        "redirect_uri" =>
          String.trim_trailing(SalixWeb.Application.public_base_url(), "/") <>
            "/v1/oauth/mcp/callback",
        "origin" => "mcp",
        "mcp_definition_id" => current_binding["mcp_id"],
        "mcp_binding_id" => current_binding["binding_id"],
        "binding_revision" => current_binding["revision"],
        "target_ref" => current_binding["target_ref"],
        "client_registration_id" => legacy_reg_id,
        "client_source" => "dynamic",
        "oauth_metadata" => identity
      })

    assert {:page, 200, _html} =
             RemoteMCPOAuth.handle_callback(%{
               "state" => "legacy-inflight-state",
               "code" => "legacy-code"
             })

    assert Enum.any?(MockOAuthMCP.token_requests(ctx.mock), fn req ->
             req["grant_type"] == "authorization_code" and
               req["client_id"] == "legacy-salix-client" and
               req["code"] == "legacy-code"
           end)

    # Completing a fresh "Salix" authorization uses salix-dcr-client-1 and revokes the
    # previous legacy connection using legacy-salix-client.
    assert {:ok, reauth} =
             RemoteMCPOAuth.start_authorization(
               ctx.tenant_id,
               ctx.group_id,
               ctx.binding["binding_id"]
             )

    assert length(MockOAuthMCP.registrations(ctx.mock)) == 1

    assert {:page, 200, _html} =
             RemoteMCPOAuth.handle_callback(%{
               "state" => reauth["state"],
               "code" => "salix-code"
             })

    assert Enum.any?(MockOAuthMCP.token_requests(ctx.mock), fn req ->
             req["grant_type"] == "authorization_code" and
               req["client_id"] == "salix-dcr-client-1" and
               req["code"] == "salix-code"
           end)

    assert Enum.any?(MockOAuthMCP.revocations(ctx.mock), fn req ->
             req["client_id"] == "legacy-salix-client"
           end)

    # Disconnecting the new "Salix" connection revokes with salix-dcr-client-1.
    assert :ok =
             RemoteMCPOAuth.disconnect(
               ctx.tenant_id,
               ctx.group_id,
               ctx.binding["binding_id"]
             )

    assert Enum.any?(MockOAuthMCP.revocations(ctx.mock), fn req ->
             req["client_id"] == "salix-dcr-client-1"
           end)
  end
end
