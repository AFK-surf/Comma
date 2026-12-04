defmodule SalixWeb.GitHubTokenTest do
  use ExUnit.Case, async: false

  alias Salix.Control.OAuthBindings
  alias SalixStore.Ids
  alias SalixStore.OAuth

  setup do
    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    {:ok, tenant_id: tenant_id, group_id: group_id}
  end

  test "returns :github_not_connected when no GitHub binding exists", %{
    tenant_id: tenant_id,
    group_id: group_id
  } do
    assert {:error, :github_not_connected} = SalixWeb.GitHub.token(tenant_id, group_id)
  end

  test "returns :github_not_connected when the binding's OAuth connection record is missing", %{
    tenant_id: tenant_id,
    group_id: group_id
  } do
    missing_conn = "conn-missing-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    assert {:ok, _, _} = OAuthBindings.put(tenant_id, group_id, "github", "github", missing_conn)

    assert {:error, :github_not_connected} = SalixWeb.GitHub.token(tenant_id, group_id)
  end

  test "returns :github_reauthorization_required when the connection requires reauthorization", %{
    tenant_id: tenant_id,
    group_id: group_id
  } do
    conn_id = "conn-reauth-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert :ok =
             OAuth.put(conn_id, %{
               "connection_id" => conn_id,
               "tenant" => tenant_id,
               "provider" => "github",
               "access_token" => "ghu_old",
               "status" => "reauthorization_required"
             })

    assert {:ok, _, _} = OAuthBindings.put(tenant_id, group_id, "github", "github", conn_id)

    assert {:error, :github_reauthorization_required} = SalixWeb.GitHub.token(tenant_id, group_id)
  end

  test "returns :github_unavailable when refreshing an expired connection fails", %{
    tenant_id: tenant_id,
    group_id: group_id
  } do
    conn_id = "conn-expired-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    expired_at = SystemsClock.system_time(:millisecond) - 60_000

    assert :ok =
             OAuth.put(conn_id, %{
               "connection_id" => conn_id,
               "tenant" => tenant_id,
               "provider" => "github",
               "access_token" => "ghu_expired",
               "refresh_token" => "ghr_refresh",
               "expires_at" => expired_at,
               "status" => "active"
             })

    assert {:ok, _, _} = OAuthBindings.put(tenant_id, group_id, "github", "github", conn_id)

    assert {:error, :github_unavailable} = SalixWeb.GitHub.token(tenant_id, group_id)
  end

  test "returns the active token and expires_at when valid", %{
    tenant_id: tenant_id,
    group_id: group_id
  } do
    conn_id = "conn-ok-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    expires_at = SystemsClock.system_time(:millisecond) + 3_600_000

    assert :ok =
             OAuth.put(conn_id, %{
               "connection_id" => conn_id,
               "tenant" => tenant_id,
               "provider" => "github",
               "access_token" => "ghu_valid_token",
               "expires_at" => expires_at,
               "status" => "active"
             })

    assert {:ok, _, _} = OAuthBindings.put(tenant_id, group_id, "github", "github", conn_id)

    assert {:ok, %{token: "ghu_valid_token", expires_at: ^expires_at}} =
             SalixWeb.GitHub.token(tenant_id, group_id)
  end
end
