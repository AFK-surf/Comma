defmodule SalixWeb.Dashboard.AuthTest do
  @moduledoc """
  Dashboard admin-token login gating. The dashboard endpoint runs
  with `server: false`, so LiveViewTest drives it directly (no listener).
  """
  use SystemsClock.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Plug.Conn
  import Plug.Test

  alias SalixWeb.Dashboard.Auth

  @endpoint SalixWeb.DashboardEndpoint
  # config/test.exs sets :salix_web, :api_token to "test-token".
  @token "test-token"

  setup do
    prev_api_token = SystemsRuntime.get_env(:salix_web, :api_token)
    SystemsRuntime.put_env(:salix_web, :api_token, @token)

    on_exit(fn ->
      if prev_api_token do
        SystemsRuntime.put_env(:salix_web, :api_token, prev_api_token)
      else
        SystemsRuntime.delete_env(:salix_web, :api_token)
      end
    end)
  end

  describe "verify_token/1" do
    test "accepts the configured admin token and rejects others" do
      assert Auth.verify_token(@token)
      refute Auth.verify_token("wrong")
      refute Auth.verify_token("")
      refute Auth.verify_token(nil)
    end
  end

  describe "authentication gate" do
    test "anonymous /dash redirects to login" do
      conn = build_conn() |> Plug.Test.init_test_session(%{})
      assert {:error, {:redirect, %{to: "/dash/login"}}} = live(conn, "/dash")
    end

    test "the admin session cookie is secure and rides only /dash" do
      # (Garden finding #22): the signed session cookie never leaves the
      # dashboard's own paths, and rides only a secure connection.
      conn = post(build_conn(), "/dash/session", %{"token" => @token})
      assert [cookie] = get_resp_header(conn, "set-cookie")
      cookie = String.downcase(cookie)
      assert cookie =~ "_salix_dash_key="
      assert cookie =~ "secure"
      assert cookie =~ "path=/dash"
    end

    test "authenticated /dash renders the home page" do
      {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Home"})
      tenant_id = tenant["tenant_id"]

      conn =
        build_conn()
        |> Plug.Test.init_test_session(%{"admin_authed" => true, "current_tenant" => tenant_id})

      {:ok, _view, html} = live(conn, "/dash")
      assert html =~ "Salix Admin"
    end
  end
end
