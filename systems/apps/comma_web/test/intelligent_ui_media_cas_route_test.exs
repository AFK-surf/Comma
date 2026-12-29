defmodule CommaWeb.IntelligentUIMediaCASRouteTest do
  use SystemsClock.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias Comma.Accounts
  alias SalixStore.IntelligentUI.MediaCAS

  @router_opts CommaWeb.Router.init([])
  @png_bytes <<0x89, "PNG\r\n", 0x1A, "\n", 13::big-32, "IHDR", 0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0,
               0, 0>>

  defmodule FailingS3Backend do
    def get(_key, _opts), do: {:error, :timeout}
    def put(_key, _body, _opts), do: {:error, :timeout}
    def head(_key), do: {:error, :timeout}
    def delete(_key, _opts), do: {:error, :timeout}
    def list(_prefix, _opts), do: {:error, :timeout}
  end

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    on_exit(fn -> CommaWeb.TestRepoSandbox.stop_owner(owner) end)

    prev_secret = SystemsRuntime.get_env(:salix_store, :intelligent_ui_media_secret)
    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :intelligent_ui_media_secret, "route-test-secret-v1")

    on_exit(fn ->
      restore_env(:salix_store, :intelligent_ui_media_secret, prev_secret)
      restore_env(:salix_store, :s3_backend, prev_backend)
    end)

    suffix = SystemsRuntime.Proc.uuid()
    {:ok, user} = Accounts.create_user(%{"email" => "media-cas-#{suffix}@example.test"})
    {:ok, full_session} = Accounts.create_session(user["id"])

    {:ok, restricted_session} =
      Accounts.create_session(user["id"], restricted: true, session_source: "ops_api")

    {:ok, media} = MediaCAS.put_bytes(@png_bytes, "image/png", ttl_seconds: 300)

    %{
      user: user,
      full_session: full_session,
      restricted_session: restricted_session,
      path: media.path,
      digest: media.digest
    }
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, val), do: SystemsRuntime.put_env(app, key, val)

  test "GET /v1/comma/cas/ui/:token serves 200 with Bearer token and strict security headers", %{
    full_session: session,
    path: path
  } do
    conn =
      conn(:get, path)
      |> put_req_header("authorization", "Bearer #{session["token"]}")
      |> CommaWeb.Router.call(@router_opts)

    assert conn.status == 200
    assert conn.resp_body == @png_bytes
    assert get_resp_header(conn, "content-type") == ["image/png"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(conn, "content-security-policy") == ["default-src 'none'; sandbox"]
    assert [cc] = get_resp_header(conn, "cache-control")
    assert String.starts_with?(cc, "private, max-age=")
  end

  test "GET /v1/comma/cas/ui/:token serves 200 with Web Cookie + allowed Origin, and OPTIONS returns 204",
       %{full_session: session, path: path} do
    origin = SystemsRuntime.get_env(:comma_web, :web_cookie_origin)
    cookie_name = CommaWeb.SessionCookie.cookie_name()

    opt_conn =
      conn(:options, path)
      |> put_req_header("origin", origin)
      |> put_req_header("access-control-request-method", "GET")
      |> CommaWeb.Router.call(@router_opts)

    assert opt_conn.status == 204
    assert get_resp_header(opt_conn, "access-control-allow-origin") == [origin]

    get_conn =
      conn(:get, path)
      |> put_req_header("origin", origin)
      |> put_req_header("x-comma-session-transport", "cookie")
      |> put_req_header("x-comma-session-lifecycle-version", "1")
      |> put_req_header("x-comma-expected-auth-session-id", session["id"])
      |> put_req_cookie(cookie_name, session["token"])
      |> CommaWeb.Router.call(@router_opts)

    assert get_conn.status == 200
    assert get_conn.resp_body == @png_bytes
    assert get_resp_header(get_conn, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(get_conn, "content-security-policy") == ["default-src 'none'; sandbox"]
  end

  test "enforces auth boundaries: anonymous 401, restricted session 403, tampered/expired 404", %{
    full_session: session,
    restricted_session: restricted,
    path: path,
    digest: digest
  } do
    anon = conn(:get, path) |> CommaWeb.Router.call(@router_opts)
    assert anon.status == 401

    guest =
      conn(:get, path)
      |> put_req_header("authorization", "Bearer #{restricted["token"]}")
      |> CommaWeb.Router.call(@router_opts)

    assert guest.status == 403

    tampered =
      conn(:get, path <> "x")
      |> put_req_header("authorization", "Bearer #{session["token"]}")
      |> CommaWeb.Router.call(@router_opts)

    assert tampered.status == 404

    {:ok, expired_path, _exp} =
      MediaCAS.sign_path(digest, "png", ttl_seconds: 60, now: 1_000_000)

    expired =
      conn(:get, expired_path)
      |> put_req_header("authorization", "Bearer #{session["token"]}")
      |> CommaWeb.Router.call(@router_opts)

    assert expired.status == 404
  end

  test "maps signing_not_configured and S3 backend failures to 503 (never 400 leaking internal atoms)",
       %{full_session: session, path: path} do
    # 1. S3 backend timeout -> 503
    SystemsRuntime.put_env(:salix_store, :s3_backend, FailingS3Backend)

    s3_err =
      conn(:get, path)
      |> put_req_header("authorization", "Bearer #{session["token"]}")
      |> CommaWeb.Router.call(@router_opts)

    assert s3_err.status == 503
    refute s3_err.resp_body =~ "storage_error"

    # 2. Missing signing secret -> 503
    prev_lpa = SystemsRuntime.get_env(:comma_web, :link_preview_avatar_secret)
    prev_cw_tok = SystemsRuntime.get_env(:comma_web, :api_token)
    prev_sw_tok = SystemsRuntime.get_env(:salix_web, :api_token)

    on_exit(fn ->
      restore_env(:comma_web, :link_preview_avatar_secret, prev_lpa)
      restore_env(:comma_web, :api_token, prev_cw_tok)
      restore_env(:salix_web, :api_token, prev_sw_tok)
    end)

    SystemsRuntime.delete_env(:salix_store, :intelligent_ui_media_secret)
    SystemsRuntime.delete_env(:comma_web, :link_preview_avatar_secret)
    SystemsRuntime.delete_env(:comma_web, :api_token)
    SystemsRuntime.delete_env(:salix_web, :api_token)

    no_secret =
      conn(:get, path)
      |> put_req_header("authorization", "Bearer #{session["token"]}")
      |> CommaWeb.Router.call(@router_opts)

    assert no_secret.status == 503
    refute no_secret.resp_body =~ "signing_not_configured"
  end
end
