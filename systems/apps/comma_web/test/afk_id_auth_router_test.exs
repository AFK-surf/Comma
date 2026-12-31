defmodule CommaWeb.AfkIdAuthRouterTest do
  use Comma.DataCase, async: false

  @moduletag database_isolation: "SERIALIZABLE"

  alias Comma.{Accounts, AfkIdTestKeys}
  alias Comma.Accounts.User
  alias Comma.AfkIdAuth.JWKS

  @issuer "https://auth.afk.surf"
  @client_id "monoid-link-web"
  @redirect_uri "https://monoid.link/auth/callback"
  @verifier "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
  @monoid_origin "https://monoid.link"
  @web_origin "http://127.0.0.1:5174"

  setup_all do
    %{key: AfkIdTestKeys.generate_key("afk-router-k1")}
  end

  setup %{key: key} do
    previous_afk = SystemsRuntime.get_env(:comma_core, :afk_id_auth)
    previous_monoid_origins = SystemsRuntime.get_env(:comma_web, :monoid_link_origins)
    previous_allowed_origins = SystemsRuntime.get_env(:comma_web, :allowed_origins)
    previous_web_cookie = SystemsRuntime.get_env(:comma_web, :web_cookie_origin)

    start_supervised!({JWKS, name: JWKS})
    token_reply = start_supervised!({Agent, fn -> {:ok, %{status: 400, body: "{}"}} end})

    http_client = fn
      :get, "https://auth.afk.surf/.well-known/jwks.json", _opts ->
        jwk = %{
          "kty" => "AKP",
          "alg" => "ML-DSA-87",
          "use" => "sig",
          "kid" => key.kid,
          "pub" => Base.url_encode64(key.pub, padding: false)
        }

        {:ok, %{status: 200, body: Jason.encode!(%{"keys" => [jwk]})}}

      :post, "https://auth.afk.surf/oauth2/token", _opts ->
        Agent.get(token_reply, & &1)
    end

    SystemsRuntime.put_env(
      :comma_core,
      :afk_id_auth,
      Keyword.merge(
        [
          issuer: @issuer,
          client_ids: [@client_id],
          http_client: http_client
        ],
        AfkIdTestKeys.verifier_opts()
      )
    )

    SystemsRuntime.put_env(:comma_web, :monoid_link_origins, [@monoid_origin])
    SystemsRuntime.put_env(:comma_web, :web_cookie_origin, @web_origin)
    SystemsRuntime.put_env(:comma_web, :allowed_origins, [@web_origin, "http://127.0.0.1:4175"])

    on_exit(fn ->
      restore(:comma_core, :afk_id_auth, previous_afk)
      restore(:comma_web, :monoid_link_origins, previous_monoid_origins)
      restore(:comma_web, :allowed_origins, previous_allowed_origins)
      restore(:comma_web, :web_cookie_origin, previous_web_cookie)
    end)

    %{token_reply: token_reply}
  end

  test "POST /v1/comma/auth/afk-id works with Bearer without Origin", ctx do
    email = unique_email("router-bearer")
    set_id_token(ctx, email)

    conn =
      Plug.Test.conn(:post, "/v1/comma/auth/afk-id", Jason.encode!(valid_body()))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("x-comma-session-transport", "bearer")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)
    assert is_binary(body["token"])
    assert body["user"]["email"] == email
    assert body["workspace_bootstrap"]["status"] in ["ready", "provisioning"]
  end

  test "monoid_link_origins allows Bearer-only CORS preflight and POST without credentials",
       ctx do
    for path <- [
          "/v1/comma/auth/afk-id",
          "/v1/comma/monoid-link",
          "/v1/comma/monoid-link/workspaces"
        ] do
      preflight =
        Plug.Test.conn(:options, path)
        |> Plug.Conn.put_req_header("origin", @monoid_origin)
        |> Plug.Conn.put_req_header("access-control-request-method", "POST")
        |> Plug.Conn.put_req_header(
          "access-control-request-headers",
          "authorization, content-type"
        )
        |> CommaWeb.Router.call(CommaWeb.Router.init([]))

      assert preflight.status == 204

      assert Plug.Conn.get_resp_header(preflight, "access-control-allow-origin") == [
               @monoid_origin
             ]

      assert Plug.Conn.get_resp_header(preflight, "vary") == ["origin"]
      assert Plug.Conn.get_resp_header(preflight, "access-control-allow-credentials") == []

      assert Plug.Conn.get_resp_header(preflight, "access-control-allow-headers") == [
               "Authorization, Content-Type"
             ]
    end

    email = unique_email("router-monoid")
    set_id_token(ctx, email)

    conn =
      Plug.Test.conn(:post, "/v1/comma/auth/afk-id", Jason.encode!(valid_body()))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("origin", @monoid_origin)
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert conn.status == 200
    assert Plug.Conn.get_resp_header(conn, "access-control-allow-origin") == [@monoid_origin]
    assert Plug.Conn.get_resp_header(conn, "vary") == ["origin"]
    assert Plug.Conn.get_resp_header(conn, "access-control-allow-credentials") == []
    assert Plug.Conn.get_resp_header(conn, "set-cookie") == []
    body = Jason.decode!(conn.resp_body)
    assert is_binary(body["token"])
    assert body["user"]["email"] == email
  end

  test "monoid_link_origins rejects cookie and web-cookie transport headers with 403 and blocks other paths",
       ctx do
    set_id_token(ctx, unique_email("router-blocked"))

    # Transport header on POST
    with_transport =
      Plug.Test.conn(:post, "/v1/comma/auth/afk-id", Jason.encode!(valid_body()))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("origin", @monoid_origin)
      |> Plug.Conn.put_req_header("x-comma-session-transport", "cookie")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert with_transport.status == 403

    assert Jason.decode!(with_transport.resp_body) == %{
             "error" => "web_cookie_origin_not_allowed"
           }

    # Session cookie on POST
    with_cookie =
      Plug.Test.conn(:post, "/v1/comma/auth/afk-id", Jason.encode!(valid_body()))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("origin", @monoid_origin)
      |> Plug.Conn.put_req_header("cookie", "#{CommaWeb.SessionCookie.cookie_name()}=fake-cookie")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert with_cookie.status == 403
    assert Jason.decode!(with_cookie.resp_body) == %{"error" => "web_cookie_origin_not_allowed"}

    # Preflight requesting x-comma-session-transport
    bad_preflight =
      Plug.Test.conn(:options, "/v1/comma/auth/afk-id")
      |> Plug.Conn.put_req_header("origin", @monoid_origin)
      |> Plug.Conn.put_req_header("access-control-request-method", "POST")
      |> Plug.Conn.put_req_header("access-control-request-headers", "x-comma-session-transport")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert bad_preflight.status == 403
    assert Jason.decode!(bad_preflight.resp_body) == %{"error" => "web_cookie_origin_not_allowed"}

    # Unrelated path from monoid.link origin is rejected
    other_path =
      Plug.Test.conn(:get, "/v1/comma/workspaces")
      |> Plug.Conn.put_req_header("origin", @monoid_origin)
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert other_path.status == 403
    assert Jason.decode!(other_path.resp_body) == %{"error" => "origin_not_allowed"}

    # Unknown origin calling /v1/comma/auth/afk-id is rejected
    evil_origin =
      Plug.Test.conn(:post, "/v1/comma/auth/afk-id", Jason.encode!(valid_body()))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("origin", "https://evil.example")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert evil_origin.status == 403
    assert Jason.decode!(evil_origin.resp_body) == %{"error" => "origin_not_allowed"}
  end

  test "Comma web cookie origin sets session cookie, omits token from body, and surfaces workspace_bootstrap",
       ctx do
    email = unique_email("router-cookie")
    set_id_token(ctx, email)

    conn =
      Plug.Test.conn(:post, "/v1/comma/auth/afk-id", Jason.encode!(valid_body()))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("origin", @web_origin)
      |> Plug.Conn.put_req_header("x-comma-session-transport", "cookie")
      |> Plug.Conn.put_req_header("x-comma-session-lifecycle-version", "1")
      |> Plug.Conn.put_req_header("x-comma-expected-auth-session-id", "none")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert conn.status == 200
    assert Plug.Conn.get_resp_header(conn, "access-control-allow-credentials") == ["true"]

    assert Enum.any?(
             Plug.Conn.get_resp_header(conn, "set-cookie"),
             &String.contains?(&1, CommaWeb.SessionCookie.cookie_name())
           )

    body = Jason.decode!(conn.resp_body)
    refute Map.has_key?(body, "token")
    assert body["user"]["email"] == email
    assert body["workspace_bootstrap"]["status"] in ["ready", "provisioning"]
  end

  test "maps disabled user to 403 and unverified email to 401", ctx do
    email = unique_email("router-disabled")
    {:ok, user} = Accounts.create_user(%{"email" => email})
    Repo.get!(User, user["id"]) |> Ecto.Changeset.change(status: "disabled") |> Repo.update!()
    set_id_token(ctx, email)

    disabled_conn =
      Plug.Test.conn(:post, "/v1/comma/auth/afk-id", Jason.encode!(valid_body()))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("x-comma-session-transport", "bearer")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert disabled_conn.status == 403
    assert Jason.decode!(disabled_conn.resp_body) == %{"error" => "disabled"}

    set_id_token(ctx, unique_email("router-unverified"), %{"email_verified" => false})

    unverified_conn =
      Plug.Test.conn(:post, "/v1/comma/auth/afk-id", Jason.encode!(valid_body()))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("x-comma-session-transport", "bearer")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert unverified_conn.status == 401
    assert Jason.decode!(unverified_conn.resp_body) == %{"error" => "email_not_verified"}
  end

  test "maps hard workspace bootstrap failure to 503 workspace_unavailable", ctx do
    email = unique_email("router-ws-fail")
    {:ok, user} = Accounts.create_user(%{"email" => email})
    assert {:ok, ws} = Comma.Workspaces.create_for_user(user["id"])

    Repo.get!(Comma.Data.Workspace, ws["id"])
    |> Ecto.Changeset.change(status: "provisioning_failed")
    |> Repo.update!()

    set_id_token(ctx, email)

    conn =
      Plug.Test.conn(:post, "/v1/comma/auth/afk-id", Jason.encode!(valid_body()))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("x-comma-session-transport", "bearer")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert conn.status == 503
    assert Jason.decode!(conn.resp_body) == %{"error" => "workspace_unavailable"}
  end

  defp valid_body do
    %{
      "code" => "code-router-1",
      "code_verifier" => @verifier,
      "redirect_uri" => @redirect_uri,
      "client_id" => @client_id
    }
  end

  defp set_id_token(%{key: key, token_reply: agent}, email, overrides \\ %{}) do
    t = SystemsClock.system_time(:second)

    claims =
      Map.merge(
        %{
          "iss" => @issuer,
          "sub" => "afk-router-sub-#{SystemsRuntime.Proc.unique_integer([:positive])}",
          "aud" => @client_id,
          "exp" => t + 3600,
          "iat" => t,
          "email" => email,
          "email_verified" => true
        },
        overrides
      )

    header = %{"alg" => "ML-DSA-87", "kid" => key.kid, "typ" => "JWT"}
    h = Base.url_encode64(Jason.encode!(header), padding: false)
    p = Base.url_encode64(Jason.encode!(claims), padding: false)
    sig = AfkIdTestKeys.sign(key, "#{h}.#{p}")
    id_token = "#{h}.#{p}.#{Base.url_encode64(sig, padding: false)}"

    Agent.update(agent, fn _ ->
      {:ok, %{status: 200, body: Jason.encode!(%{"id_token" => id_token})}}
    end)
  end

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  defp unique_email(prefix),
    do: "#{prefix}-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
end
