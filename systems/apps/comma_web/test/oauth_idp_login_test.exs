defmodule CommaWeb.OauthIdpLoginTest do
  # async: false — the KEK, endpoint flags and provider settings live in application config.
  use SystemsClock.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias Boruta.Ecto.Admin
  alias Comma.Accounts.Identity
  alias Comma.Auth.AppleKeys

  @opts CommaWeb.Router.init([])
  @redirect_uri "https://vibe.example.com/callback"
  @issuer "https://comma.test"
  @google_client_id "comma-web-test.apps.googleusercontent.com"
  @apple_web_client_id "surf.afk.auth.test"
  @session_cookie "comma_session"

  defmodule RecordingEmailDelivery do
    @behaviour Comma.EmailDelivery

    @impl true
    def send_login_code(email, code, opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:comma_core, :email_delivery_test_pid),
        {:mail_language, email, opts.locale}
      )

      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:comma_core, :email_delivery_test_pid),
        {:login_code, email, code}
      )

      :ok
    end
  end

  setup_all do
    apple_key = JOSE.JWK.generate_key({:rsa, 2048})
    {_, apple_public} = apple_key |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()

    apple_public =
      Map.merge(apple_public, %{"kid" => "apple-test", "alg" => "RS256", "use" => "sig"})

    team_key = JOSE.JWK.generate_key({:ec, "P-256"})
    {_, team_pem} = JOSE.JWK.to_pem(team_key)
    %{apple_key: apple_key, apple_public: apple_public, team_key: team_key, team_pem: team_pem}
  end

  # Google and Apple account resolution runs SERIALIZABLE transactions, which
  # cannot nest in the sandbox transaction: those tests use real connections
  # and clear the IdP tables around themselves.
  @idp_tables "oauth_clients, oauth_scopes, comma_oauth_authorize_requests, comma_oauth_signing_keys"

  setup %{apple_public: apple_public, team_pem: team_pem} = context do
    owner =
      if context[:database_isolation] do
        owner = CommaWeb.TestRepoSandbox.start_owner!(:multi_connection)
        Comma.Repo.query!("TRUNCATE #{@idp_tables} CASCADE")
        owner
      else
        CommaWeb.TestRepoSandbox.start_owner!(:transaction)
      end

    Comma.AuthChallengeStore.Memory.reset!()

    previous =
      for {app, key} <- [
            {:comma_core, :oauth_idp},
            {:comma_web, :oauth_idp_enabled},
            {:comma_web, :oauth_idp_hosted_login},
            {:comma_web, :oauth_idp_brand_name},
            {:comma_web, :oauth_idp_additional_issuers},
            {:comma_web, :session_cookie},
            {:comma_core, :oauth_idp_rate_limit},
            {:comma_core, :google_auth},
            {:comma_core, :apple_auth},
            {:comma_core, :auth},
            {:comma_core, :email_delivery_test_pid},
            {:comma_core, :google_adapter_fake_credentials},
            {:comma_core, :google_adapter_fake_exchange_pid}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:comma_core, :oauth_idp, kek: :crypto.hash(:sha256, "idp-login-kek"))
    SystemsRuntime.put_env(:comma_web, :oauth_idp_enabled, true)
    SystemsRuntime.put_env(:comma_web, :oauth_idp_hosted_login, true)
    SystemsRuntime.put_env(:comma_web, :oauth_idp_brand_name, "AFK")

    SystemsRuntime.put_env(:comma_core, :oauth_idp_rate_limit,
      token: [burst: 10_000, rate: 1000.0],
      authorize: [burst: 10_000, rate: 1000.0]
    )

    SystemsRuntime.put_env(
      :comma_core,
      :google_auth,
      Keyword.put(
        SystemsRuntime.get_env(:comma_core, :google_auth, []),
        :web_client_secret,
        "comma-web-test-client-secret"
      )
    )

    SystemsRuntime.put_env(:comma_core, :apple_auth,
      web_client_id: @apple_web_client_id,
      team_id: "TEAMTEST01",
      key_id: "KEYTEST001",
      private_key: team_pem,
      request_options: [plug: {Req.Test, __MODULE__}]
    )

    SystemsRuntime.put_env(
      :comma_core,
      :auth,
      Keyword.merge(SystemsRuntime.get_env(:comma_core, :auth, []),
        email_delivery: RecordingEmailDelivery,
        expose_codes: false
      )
    )

    SystemsRuntime.put_env(:comma_core, :email_delivery_test_pid, SystemsRuntime.Proc.self())

    SystemsRuntime.put_env(
      :comma_core,
      :google_adapter_fake_exchange_pid,
      SystemsRuntime.Proc.self()
    )

    Req.Test.stub(__MODULE__, fn conn -> Req.Test.json(conn, %{"keys" => [apple_public]}) end)
    keys = start_supervised!(AppleKeys)
    Req.Test.allow(__MODULE__, SystemsRuntime.Proc.self(), keys)

    on_exit(fn ->
      if owner == :multi_connection, do: Comma.Repo.query!("TRUNCATE #{@idp_tables} CASCADE")
      CommaWeb.TestRepoSandbox.stop_owner(owner)

      for {app, key, value} <- previous do
        if value == nil,
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    _kid = Comma.OauthIdp.SigningKeys.provision_initial!()

    for name <- ["openid", "email", "profile"] do
      {:ok, _scope} = Admin.create_scope(%{name: name, public: true})
    end

    %{
      first_party: create_client!("Monoid", true),
      third_party: create_client!("VibeSketch", false)
    }
  end

  defp create_client!(name, first_party) do
    {:ok, client} =
      Admin.create_client(%{
        name: name,
        redirect_uris: [@redirect_uri],
        supported_grant_types: ["authorization_code"],
        access_token_ttl: 600,
        authorization_code_ttl: 60,
        id_token_ttl: 600,
        id_token_signature_alg: "RS256",
        pkce: true,
        metadata: if(first_party, do: %{"comma_first_party" => true}, else: %{})
      })

    client
  end

  ## Browser helpers

  defp call(conn), do: CommaWeb.Router.call(conn, @opts)

  defp with_cookies(conn, cookies) do
    case Enum.reject(cookies, fn {_name, value} -> is_nil(value) end) do
      [] ->
        conn

      pairs ->
        put_req_header(conn, "cookie", Enum.map_join(pairs, "; ", fn {n, v} -> "#{n}=#{v}" end))
    end
  end

  defp pkce_pair do
    verifier = Base.url_encode64(SystemsRuntime.Proc.random_bytes(48), padding: false)
    challenge = :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)
    {verifier, challenge}
  end

  defp authorize(client, challenge, cookies \\ [], overrides \\ %{}) do
    params =
      Map.merge(
        %{
          "response_type" => "code",
          "client_id" => client.id,
          "redirect_uri" => @redirect_uri,
          "scope" => "openid email profile",
          "state" => "opaque-state",
          "nonce" => "login-nonce",
          "code_challenge" => challenge,
          "code_challenge_method" => "S256"
        },
        overrides
      )

    conn(:get, "/oauth2/authorize", params) |> with_cookies(cookies) |> call()
  end

  defp stash!(client, challenge, cookies \\ [], overrides \\ %{}) do
    response = authorize(client, challenge, cookies, overrides)
    assert response.status == 302
    [location] = get_resp_header(response, "location")
    uri = URI.parse(location)
    assert "#{uri.scheme}://#{uri.host}" == @issuer
    assert uri.path == "/oauth2/login"
    assert %{"handle" => handle} = URI.decode_query(uri.query)
    handle
  end

  defp login_page(handle, cookies \\ []) do
    conn(:get, "/oauth2/login", %{"handle" => handle}) |> with_cookies(cookies) |> call()
  end

  defp hidden(html, name) do
    [_, value] = Regex.run(~r/name="#{name}" value="([^"]*)"/, html)
    value
  end

  defp post_login(params, opts \\ []) do
    conn =
      conn(:post, "/oauth2/login", URI.encode_query(params))
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> with_cookies(Keyword.get(opts, :cookies, []))
      |> put_req_header("accept-language", Keyword.get(opts, :language, "en"))

    case Keyword.get(opts, :origin, @issuer) do
      nil -> conn
      origin -> put_req_header(conn, "origin", origin)
    end
    |> call()
  end

  defp form(page, extra) do
    Map.merge(
      %{
        "handle" => hidden(page.resp_body, "handle"),
        "_csrf_token" => hidden(page.resp_body, "_csrf_token")
      },
      extra
    )
  end

  defp location!(response) do
    [location] = get_resp_header(response, "location")
    location
  end

  defp session_cookie!(response) do
    cookie = response.resp_cookies[@session_cookie]
    assert cookie.http_only
    assert cookie.same_site == "Lax"
    assert cookie.path == "/"
    cookie.value
  end

  defp resume!(response, session_token) do
    location = location!(response)
    assert String.starts_with?(location, @issuer <> "/oauth2/authorize?resume=")
    %{"resume" => handle} = location |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    conn(:get, "/oauth2/authorize", %{"resume" => handle})
    |> with_cookies([{@session_cookie, session_token}])
    |> call()
  end

  defp redeem!(client, response, verifier) do
    location = location!(response)
    assert String.starts_with?(location, @redirect_uri)
    %{"code" => code, "state" => "opaque-state"} = URI.decode_query(URI.parse(location).query)

    token =
      conn(
        :post,
        "/oauth2/token",
        URI.encode_query(%{
          "grant_type" => "authorization_code",
          "client_id" => client.id,
          "code" => code,
          "redirect_uri" => @redirect_uri,
          "code_verifier" => verifier
        })
      )
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> call()

    assert token.status == 200
    id_token = Jason.decode!(token.resp_body)["id_token"]
    jwks = Jason.decode!(call(conn(:get, "/.well-known/jwks.json")).resp_body)["keys"]

    assert {true, jwt, _jws} =
             JOSE.JWT.verify_strict(JOSE.JWK.from_map(hd(jwks)), ["RS256"], id_token)

    jwt.fields
  end

  defp email_login!(handle, email) do
    page = login_page(handle)
    code_page = post_login(form(page, %{"via" => "email", "email" => email}))
    assert code_page.status == 200
    assert code_page.resp_body =~ "Check your email"
    assert_received {:login_code, ^email, code}

    post_login(
      form(code_page, %{
        "via" => "code",
        "kind" => "email",
        "challenge_id" => hidden(code_page.resp_body, "challenge_id"),
        "code" => code
      })
    )
  end

  defp native_post(path, body) do
    conn(:post, path, Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-comma-session-transport", "bearer")
    |> call()
  end

  defp grant_cookie!(response) do
    [{name, cookie}] =
      Enum.filter(response.resp_cookies, fn {name, _cookie} ->
        String.starts_with?(name, "comma_oauth_login_") or
          String.starts_with?(name, "__Host-comma_oauth_login_")
      end)

    {name, cookie}
  end

  defp resume_handle(handle, session_token) do
    conn(:get, "/oauth2/authorize", %{"resume" => handle})
    |> with_cookies([{@session_cookie, session_token}])
    |> call()
  end

  defp query(location), do: location |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

  ## The page

  describe "hosted login page" do
    test "weighted language selection covers login, code delivery and terminal errors", %{
      third_party: client
    } do
      {_verifier, challenge} = pkce_pair()
      handle = stash!(client, challenge)
      language = "en;q=0.2, zh-CN;q=0.9"

      get = fn id ->
        conn(:get, "/oauth2/login", %{"handle" => id})
        |> put_req_header("accept-language", language)
        |> call()
      end

      page = get.(handle)
      assert page.resp_body =~ "使用邮箱继续"
      assert page.resp_body =~ ~s(lang="zh-Hans")
      assert get_resp_header(page, "referrer-policy") == ["same-origin"]
      assert [csp] = get_resp_header(page, "content-security-policy")
      assert csp =~ "default-src 'none'"
      email = "lin@example.com"
      code = post_login(form(page, %{"via" => "email", "email" => email}), language: language)
      assert code.resp_body =~ "请查收邮件"
      assert_received {:mail_language, ^email, "zh-CN"}
      error = get.(SystemsRuntime.Proc.uuid())
      assert error.resp_body =~ "登录请求已失效"
      assert error.resp_body =~ "authorization_request_expired"
      refute error.resp_body =~ "<a "
      refute error.resp_body =~ "<script"
    end

    test "a logged-out request lands on the issuer's own login page with every method",
         %{third_party: client} do
      {_verifier, challenge} = pkce_pair()
      handle = stash!(client, challenge)

      page = login_page(handle)
      assert page.status == 200
      assert page.resp_body =~ "Sign in to VibeSketch"
      assert page.resp_body =~ "with your AFK account"
      assert page.resp_body =~ "Continue with Google"
      assert page.resp_body =~ "Continue with Apple"
      assert page.resp_body =~ ~s(name="email")
      refute page.resp_body =~ "<script"

      assert [csp] = get_resp_header(page, "content-security-policy")
      assert csp =~ "default-src 'none'"
      assert csp =~ "frame-ancestors 'none'"
      assert csp =~ "base-uri 'none'"

      assert csp =~
               "form-action 'self' https://vibe.example.com https://accounts.google.com https://appleid.apple.com;"

      assert get_resp_header(page, "x-frame-options") == ["DENY"]
      assert get_resp_header(page, "referrer-policy") == ["same-origin"]
      assert get_resp_header(page, "cache-control") == ["no-store, no-transform"]

      # Showing the page never consumes the request.
      assert {:ok, _request} = Comma.OauthIdp.AuthorizeRequests.fetch_anonymous(handle, @issuer)
    end

    test "hostile client names are escaped; unknown, consumed and disabled handles end on a terminal page",
         %{third_party: client} do
      {:ok, hostile} =
        Admin.create_client(%{
          name: "<img src=x onerror=alert(1)>",
          redirect_uris: [@redirect_uri],
          supported_grant_types: ["authorization_code"],
          access_token_ttl: 600,
          authorization_code_ttl: 60,
          id_token_ttl: 600,
          id_token_signature_alg: "RS256",
          pkce: true
        })

      {_verifier, challenge} = pkce_pair()
      page = hostile |> stash!(challenge) |> login_page()
      refute page.resp_body =~ "<img src=x"
      assert page.resp_body =~ "&lt;img src=x"

      unknown = login_page(SystemsRuntime.Proc.uuid())
      assert unknown.status == 400
      assert unknown.resp_body =~ "expired"

      handle = stash!(client, challenge)
      {:ok, _disabled} = Comma.OauthIdp.ClientAdmin.disable(client.id)
      assert login_page(handle).status == 400
    end

    test "the page and its callbacks answer 404 while hosted login is off", %{third_party: client} do
      SystemsRuntime.put_env(:comma_web, :oauth_idp_hosted_login, false)
      {_verifier, challenge} = pkce_pair()

      # The frontend login page keeps the logged-out flow.
      response = authorize(client, challenge)
      assert location!(response) =~ "/login?oauth_handle="

      for {method, path} <- [
            get: "/oauth2/login",
            post: "/oauth2/login",
            get: "/oauth2/login/google/callback",
            post: "/oauth2/login/apple/callback",
            get: "/oauth2/login/apple/callback"
          ] do
        assert call(conn(method, path)).status == 404
      end
    end
  end

  describe "email code" do
    test "signs in on the issuer origin and resumes a first-party request with a code",
         %{first_party: client} do
      {verifier, challenge} = pkce_pair()
      handle = stash!(client, challenge)

      signed_in = email_login!(handle, "lin@example.com")
      assert signed_in.status == 303
      token = session_cookie!(signed_in)

      assert {:ok, user, %{"session_source" => "user_login"}} =
               Comma.Accounts.validate_session(token)

      assert user["email"] == "lin@example.com"

      resumed = resume!(signed_in, token)
      assert resumed.status == 302
      claims = redeem!(client, resumed, verifier)
      assert claims["sub"] == user["id"]
      assert claims["nonce"] == "login-nonce"
    end

    test "two tabs sharing one cookie jar cannot swap accounts on resume", %{first_party: client} do
      {_verifier_a, challenge_a} = pkce_pair()
      handle_a = stash!(client, challenge_a)
      {verifier_b, challenge_b} = pkce_pair()
      handle_b = stash!(client, challenge_b)

      # Tab A signs in as lin@, then tab B as other@, overwriting the shared cookie.
      _signed_in_a = email_login!(handle_a, "lin@example.com")
      signed_in_b = email_login!(handle_b, "other@example.com")
      jar = session_cookie!(signed_in_b)

      crossed = resume_handle(handle_a, jar)
      assert crossed.status == 400
      assert get_resp_header(crossed, "location") == []

      {:ok, other, _session} = Comma.Accounts.validate_session(jar)
      assert redeem!(client, resume!(signed_in_b, jar), verifier_b)["sub"] == other["id"]
    end

    test "a third-party request still shows consent, branded", %{third_party: client} do
      {_verifier, challenge} = pkce_pair()
      handle = stash!(client, challenge)
      signed_in = email_login!(handle, "lin@example.com")

      consent = resume!(signed_in, session_cookie!(signed_in))
      assert consent.status == 200
      assert consent.resp_body =~ "Sign in to VibeSketch"
      assert consent.resp_body =~ "Sign in with AFK"
      assert consent.resp_body =~ "lin@example.com"
    end

    test "a wrong code sets no session and the page asks again", %{first_party: client} do
      {_verifier, challenge} = pkce_pair()
      handle = stash!(client, challenge)
      page = login_page(handle)
      code_page = post_login(form(page, %{"via" => "email", "email" => "lin@example.com"}))
      assert_received {:login_code, "lin@example.com", code}
      wrong = if code == "000000", do: "111111", else: "000000"

      retry =
        post_login(
          form(code_page, %{
            "via" => "code",
            "kind" => "email",
            "challenge_id" => hidden(code_page.resp_body, "challenge_id"),
            "code" => wrong
          })
        )

      assert retry.status == 200
      assert retry.resp_body =~ "That code isn’t right"
      refute Map.has_key?(retry.resp_cookies, @session_cookie)
    end

    test "posts need the issuer origin and the request's own CSRF token", %{first_party: client} do
      {_verifier, challenge} = pkce_pair()
      handle = stash!(client, challenge)
      page = login_page(handle)
      params = form(page, %{"via" => "email", "email" => "lin@example.com"})

      for opts <- [[origin: "https://attacker.example.com"], [origin: nil]] do
        rejected = post_login(params, opts)
        assert rejected.status == 400
        refute rejected.resp_body =~ "Check your email"
      end

      assert post_login(%{params | "_csrf_token" => "forged"}).status == 400

      {_verifier, other_challenge} = pkce_pair()
      other = login_page(stash!(client, other_challenge))

      assert post_login(%{params | "_csrf_token" => hidden(other.resp_body, "_csrf_token")}).status ==
               400

      refute_received {:login_code, _email, _code}

      # The handle survived the rejected posts.
      assert post_login(params).resp_body =~ "Check your email"
    end
  end

  describe "Google" do
    @describetag database_isolation: "SERIALIZABLE"

    defp start_google!(handle) do
      page = login_page(handle)
      response = post_login(form(page, %{"via" => "google"}))
      assert response.status == 303
      location = location!(response)
      assert String.starts_with?(location, "https://accounts.google.com/o/oauth2/v2/auth?")
      {name, grant} = grant_cookie!(response)
      assert grant.http_only
      assert grant.same_site == "Lax"
      assert grant.path == "/"
      refute Map.has_key?(grant, :domain)

      assert grant.secure ==
               (SystemsRuntime.get_env(:comma_web, :session_cookie, [])[:secure] != false)

      {query(location), {name, grant.value}}
    end

    defp google_claims(params, extra) do
      Map.merge(
        %{
          "iss" => "https://accounts.google.com",
          "sub" => "google-lin-subject",
          "aud" => @google_client_id,
          "nonce" => params["nonce"],
          "email" => "lin@example.com",
          "email_verified" => true,
          "name" => "Lin"
        },
        extra
      )
    end

    defp google_callback(params, grant) do
      conn(:get, "/oauth2/login/google/callback", params)
      |> with_cookies(List.wrap(grant))
      |> call()
    end

    test "the code exchange uses PKCE and only completes in the browser that started it",
         %{first_party: client} do
      {verifier, challenge} = pkce_pair()
      handle = stash!(client, challenge)
      {params, grant} = start_google!(handle)

      assert params["client_id"] == @google_client_id
      assert params["redirect_uri"] == @issuer <> "/oauth2/login/google/callback"
      assert params["response_type"] == "code"
      assert params["code_challenge_method"] == "S256"
      assert params["scope"] == "openid email profile"

      SystemsRuntime.put_env(:comma_core, :google_adapter_fake_credentials, %{
        "google-code" => google_claims(params, %{})
      })

      callback = %{"code" => "google-code", "state" => params["state"]}

      # Another browser (no grant Cookie, or a different one) cannot finish this login.
      {grant_name, _secret} = grant

      for cookie <- [nil, "someone-elses-grant"] do
        foreign = google_callback(callback, {grant_name, cookie})
        assert foreign.status == 400
        refute Map.has_key?(foreign.resp_cookies, @session_cookie)
      end

      signed_in = google_callback(callback, grant)
      assert signed_in.status == 303

      assert_received {:google_authorization_code_exchange, "google-code", opts}
      assert opts[:client_secret] == "comma-web-test-client-secret"
      assert opts[:redirect_uri] == params["redirect_uri"]

      assert :sha256 |> :crypto.hash(opts[:pkce_verifier]) |> Base.url_encode64(padding: false) ==
               params["code_challenge"]

      token = session_cookie!(signed_in)
      assert signed_in.resp_cookies[grant_name].max_age == 0
      claims = redeem!(client, resume!(signed_in, token), verifier)
      {:ok, user, _session} = Comma.Accounts.validate_session(token)
      assert claims["sub"] == user["id"]

      # The grant is single-use.
      assert google_callback(callback, grant).status == 400
    end

    test "an existing email links only after its mailbox code", %{first_party: client} do
      {:ok, existing} = Comma.Accounts.get_or_create_user_by_email("lin@example.com")
      {verifier, challenge} = pkce_pair()
      handle = stash!(client, challenge)
      {params, grant} = start_google!(handle)

      SystemsRuntime.put_env(:comma_core, :google_adapter_fake_credentials, %{
        "google-code" => google_claims(params, %{})
      })

      code_page = google_callback(%{"code" => "google-code", "state" => params["state"]}, grant)
      assert code_page.status == 200
      assert code_page.resp_body =~ "already has an account"
      refute Map.has_key?(code_page.resp_cookies, @session_cookie)
      assert Comma.Repo.aggregate(Identity, :count) == 0
      assert_received {:login_code, "lin@example.com", code}

      linked =
        post_login(
          form(code_page, %{
            "via" => "code",
            "kind" => hidden(code_page.resp_body, "kind"),
            "challenge_id" => hidden(code_page.resp_body, "challenge_id"),
            "code" => code
          })
        )

      assert linked.status == 303
      token = session_cookie!(linked)
      assert redeem!(client, resume!(linked, token), verifier)["sub"] == existing["id"]
      assert [%Identity{provider: "google", user_id: user_id}] = Comma.Repo.all(Identity)
      assert user_id == existing["id"]
    end

    test "Google links an address it is the authority for at once, and a linked subject signs in again",
         %{first_party: client} do
      {:ok, existing} = Comma.Accounts.get_or_create_user_by_email("lin@gmail.com")

      for _round <- 1..2 do
        {verifier, challenge} = pkce_pair()
        {params, grant} = client |> stash!(challenge) |> start_google!()

        SystemsRuntime.put_env(:comma_core, :google_adapter_fake_credentials, %{
          "google-code" => google_claims(params, %{"email" => "lin@gmail.com"})
        })

        signed_in = google_callback(%{"code" => "google-code", "state" => params["state"]}, grant)
        assert signed_in.status == 303
        refute_received {:login_code, _email, _code}
        token = session_cookie!(signed_in)
        assert redeem!(client, resume!(signed_in, token), verifier)["sub"] == existing["id"]
      end

      assert [%Identity{provider: "google", user_id: user_id}] = Comma.Repo.all(Identity)
      assert user_id == existing["id"]
    end

    test "a callback for an expired request or disabled client exchanges nothing",
         %{first_party: client} do
      {_verifier, challenge} = pkce_pair()
      {params, grant} = client |> stash!(challenge) |> start_google!()

      SystemsRuntime.put_env(:comma_core, :google_adapter_fake_credentials, %{
        "google-code" => google_claims(params, %{})
      })

      {:ok, _disabled} = Comma.OauthIdp.ClientAdmin.disable(client.id)
      rejected = google_callback(%{"code" => "google-code", "state" => params["state"]}, grant)

      assert rejected.status == 400
      refute_received {:google_authorization_code_exchange, _code, _opts}
      refute Map.has_key?(rejected.resp_cookies, @session_cookie)
      assert Comma.Repo.get_by(Comma.Accounts.User, email: "lin@example.com") == nil
    end

    test "with auto_create_users off, Google creates no account", %{first_party: client} do
      SystemsRuntime.put_env(
        :comma_core,
        :auth,
        Keyword.put(SystemsRuntime.get_env(:comma_core, :auth, []), :auto_create_users, false)
      )

      {_verifier, challenge} = pkce_pair()
      {params, grant} = client |> stash!(challenge) |> start_google!()

      SystemsRuntime.put_env(:comma_core, :google_adapter_fake_credentials, %{
        "google-code" => google_claims(params, %{"email" => "new@gmail.com"})
      })

      refused = google_callback(%{"code" => "google-code", "state" => params["state"]}, grant)
      assert refused.status == 200
      assert refused.resp_body =~ "new accounts can’t be created here"
      refute Map.has_key?(refused.resp_cookies, @session_cookie)
      assert Comma.Repo.get_by(Comma.Accounts.User, email: "new@gmail.com") == nil
    end

    test "with auto_create_users off, the native Google API refuses with 403 signup_disabled" do
      SystemsRuntime.put_env(
        :comma_core,
        :auth,
        Keyword.put(SystemsRuntime.get_env(:comma_core, :auth, []), :auto_create_users, false)
      )

      attempt = native_post("/v1/comma/auth/google/attempt", %{"platform" => "web"})
      assert attempt.status == 200
      attempt = Jason.decode!(attempt.resp_body)

      SystemsRuntime.put_env(:comma_core, :google_adapter_fake_credentials, %{
        "native-credential" =>
          google_claims(attempt, %{"email" => "new@gmail.com", "aud" => attempt["client_id"]})
      })

      refused =
        native_post("/v1/comma/auth/google", %{
          "attempt_id" => attempt["attempt_id"],
          "nonce" => attempt["nonce"],
          "credential" => "native-credential"
        })

      assert refused.status == 403
      assert Jason.decode!(refused.resp_body)["error"] == "signup_disabled"
      assert Comma.Repo.get_by(Comma.Accounts.User, email: "new@gmail.com") == nil
    end

    test "two tabs started from the same cookie snapshot both finish, each with its own __Host- cookie",
         %{first_party: client} do
      SystemsRuntime.put_env(:comma_web, :session_cookie, secure: true)

      # Both tabs start before either sees the other's cookie.
      [tab_a, tab_b] =
        for _tab <- 1..2 do
          {verifier, challenge} = pkce_pair()
          handle = stash!(client, challenge)
          {params, {name, _value} = grant} = start_google!(handle)
          assert String.starts_with?(name, "__Host-comma_oauth_login_")
          %{verifier: verifier, params: params, grant: grant}
        end

      {name_a, _} = tab_a.grant
      {name_b, _} = tab_b.grant
      assert name_a != name_b
      jar = [tab_a.grant, tab_b.grant]

      SystemsRuntime.put_env(:comma_core, :google_adapter_fake_credentials, %{
        "code-a" => google_claims(tab_a.params, %{}),
        "code-b" => google_claims(tab_b.params, %{})
      })

      # Callbacks arrive in the other order; each clears only its own cookie.
      done_b = google_callback(%{"code" => "code-b", "state" => tab_b.params["state"]}, jar)
      assert done_b.status == 303
      assert done_b.resp_cookies[name_b].max_age == 0
      refute Map.has_key?(done_b.resp_cookies, name_a)

      done_a =
        google_callback(%{"code" => "code-a", "state" => tab_a.params["state"]}, [tab_a.grant])

      assert done_a.status == 303

      for {done, tab} <- [{done_a, tab_a}, {done_b, tab_b}] do
        assert redeem!(client, resume!(done, session_cookie!(done)), tab.verifier)["sub"]
      end
    end

    test "a canceled Google sign-in returns to the page without a session", %{first_party: client} do
      {_verifier, challenge} = pkce_pair()
      {params, grant} = client |> stash!(challenge) |> start_google!()

      canceled = google_callback(%{"error" => "access_denied", "state" => params["state"]}, grant)
      assert canceled.status == 200
      assert canceled.resp_body =~ "Sign-in was canceled"
      refute Map.has_key?(canceled.resp_cookies, @session_cookie)
    end
  end

  describe "Apple" do
    @describetag database_isolation: "SERIALIZABLE"

    defp start_apple!(handle) do
      page = login_page(handle)
      response = post_login(form(page, %{"via" => "apple"}))
      assert response.status == 303
      location = location!(response)
      assert String.starts_with?(location, "https://appleid.apple.com/auth/authorize?")
      {name, grant} = grant_cookie!(response)
      {query(location), {name, grant.value}}
    end

    defp apple_id_token(key, params, extra) do
      now = SystemsClock.system_time(:second)

      claims =
        Map.merge(
          %{
            "iss" => "https://appleid.apple.com",
            "aud" => @apple_web_client_id,
            "nonce" => params["nonce"],
            "sub" => "apple-lin-subject",
            "iat" => now,
            "exp" => now + 300,
            "email" => "lin@example.com",
            "email_verified" => "true"
          },
          extra
        )

      JOSE.JWT.sign(key, %{"alg" => "RS256", "kid" => "apple-test"}, claims)
      |> JOSE.JWS.compact()
      |> elem(1)
    end

    # Apple's token endpoint: it answers only a client secret signed by the team key.
    defp stub_apple!(public, team_key, id_token) do
      test_pid = SystemsRuntime.Proc.self()

      Req.Test.stub(__MODULE__, fn conn ->
        case conn.request_path do
          "/auth/keys" ->
            Req.Test.json(conn, %{"keys" => [public]})

          "/auth/token" ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            form = URI.decode_query(body)
            SystemsRuntime.Proc.send(test_pid, {:apple_token_request, form})

            {valid, jwt, _jws} =
              JOSE.JWT.verify_strict(
                JOSE.JWK.to_public(team_key),
                ["ES256"],
                form["client_secret"]
              )

            if valid and jwt.fields["sub"] == @apple_web_client_id and
                 jwt.fields["iss"] == "TEAMTEST01" and
                 jwt.fields["aud"] == "https://appleid.apple.com" do
              Req.Test.json(conn, %{"id_token" => id_token})
            else
              conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{"error" => "invalid_client"})
            end
        end
      end)
    end

    defp apple_form_post(params) do
      conn(:post, "/oauth2/login/apple/callback", URI.encode_query(params))
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> put_req_header("origin", "https://appleid.apple.com")
      |> call()
    end

    defp apple_callback(location, grant) do
      %URI{path: path, query: query} = URI.parse(location)

      conn(:get, path <> "?" <> query)
      |> with_cookies(List.wrap(grant))
      |> call()
    end

    test "form_post relays to the same-origin callback, which verifies the web audience",
         %{first_party: client, apple_key: key, apple_public: public, team_key: team_key} do
      {verifier, challenge} = pkce_pair()
      handle = stash!(client, challenge)
      {params, grant} = start_apple!(handle)

      assert params["client_id"] == @apple_web_client_id
      assert params["response_mode"] == "form_post"
      assert params["scope"] == "name email"
      assert params["redirect_uri"] == @issuer <> "/oauth2/login/apple/callback"

      stub_apple!(public, team_key, apple_id_token(key, params, %{}))

      # The cross-site POST carries no Cookie; it only relays to the GET.
      relay =
        apple_form_post(%{"code" => "apple-code", "state" => params["state"], "user" => "{}"})

      assert relay.status == 303
      relayed = location!(relay)
      assert String.starts_with?(relayed, @issuer <> "/oauth2/login/apple/callback?")
      # The code stays server-side: the URL carries only a single-use relay.
      assert %{"relay" => _relay} = query(relayed)
      assert map_size(query(relayed)) == 1
      refute relayed =~ "apple-code"
      refute relayed =~ params["state"]
      refute Map.has_key?(relay.resp_cookies, @session_cookie)

      signed_in = apple_callback(relayed, grant)
      assert signed_in.status == 303
      assert_received {:apple_token_request, form}
      assert form["code"] == "apple-code"
      assert form["client_id"] == @apple_web_client_id
      assert form["redirect_uri"] == params["redirect_uri"]

      token = session_cookie!(signed_in)
      {:ok, user, _session} = Comma.Accounts.validate_session(token)
      assert user["email"] == "lin@example.com"
      assert redeem!(client, resume!(signed_in, token), verifier)["sub"] == user["id"]

      # The relay is single-use.
      assert apple_callback(relayed, grant).status == 400
    end

    test "an ID token for another audience or nonce signs no one in",
         %{first_party: client, apple_key: key, apple_public: public, team_key: team_key} do
      for extra <- [%{"aud" => "surf.comma.ios"}, %{"nonce" => "another-attempt"}] do
        {_verifier, challenge} = pkce_pair()
        {params, grant} = client |> stash!(challenge) |> start_apple!()
        stub_apple!(public, team_key, apple_id_token(key, params, extra))

        relay = apple_form_post(%{"code" => "apple-code", "state" => params["state"]})
        rejected = apple_callback(location!(relay), grant)
        assert rejected.status == 200
        assert rejected.resp_body =~ "Sign-in didn’t complete"
        refute Map.has_key?(rejected.resp_cookies, @session_cookie)
      end

      assert Comma.Repo.get_by(Comma.Accounts.User, email: "lin@example.com") == nil
    end

    test "with auto_create_users off, Apple (web and native) refuses with signup_disabled",
         %{first_party: client, apple_key: key, apple_public: public, team_key: team_key} do
      SystemsRuntime.put_env(
        :comma_core,
        :auth,
        Keyword.put(SystemsRuntime.get_env(:comma_core, :auth, []), :auto_create_users, false)
      )

      {_verifier, challenge} = pkce_pair()
      {params, grant} = client |> stash!(challenge) |> start_apple!()
      stub_apple!(public, team_key, apple_id_token(key, params, %{}))
      relay = apple_form_post(%{"code" => "apple-code", "state" => params["state"]})
      refused = apple_callback(location!(relay), grant)
      assert refused.status == 200
      assert refused.resp_body =~ "new accounts can’t be created here"
      refute Map.has_key?(refused.resp_cookies, @session_cookie)

      SystemsRuntime.put_env(
        :comma_core,
        :apple_auth,
        Keyword.put(
          SystemsRuntime.get_env(:comma_core, :apple_auth),
          :client_id,
          "surf.comma.ios.test"
        )
      )

      attempt = native_post("/v1/comma/auth/apple/attempt", %{})
      assert attempt.status == 200
      attempt = Jason.decode!(attempt.resp_body)

      native =
        native_post("/v1/comma/auth/apple", %{
          "attempt_id" => attempt["attempt_id"],
          "identity_token" => apple_id_token(key, attempt, %{"aud" => "surf.comma.ios.test"}),
          "client_kind" => "ios",
          "client_platform" => "ios"
        })

      assert native.status == 403
      assert Jason.decode!(native.resp_body)["error"] == "signup_disabled"
      assert Comma.Repo.get_by(Comma.Accounts.User, email: "lin@example.com") == nil
    end

    test "an existing email asks for its mailbox code before linking",
         %{first_party: client, apple_key: key, apple_public: public, team_key: team_key} do
      {:ok, existing} = Comma.Accounts.get_or_create_user_by_email("lin@example.com")
      {_verifier, challenge} = pkce_pair()
      {params, grant} = client |> stash!(challenge) |> start_apple!()
      stub_apple!(public, team_key, apple_id_token(key, params, %{}))

      relay = apple_form_post(%{"code" => "apple-code", "state" => params["state"]})
      code_page = apple_callback(location!(relay), grant)
      assert code_page.status == 200
      assert code_page.resp_body =~ "already has an account"
      refute Map.has_key?(code_page.resp_cookies, @session_cookie)
      assert Comma.Repo.aggregate(Identity, :count) == 0
      assert_received {:login_code, "lin@example.com", code}

      linked =
        post_login(
          form(code_page, %{
            "via" => "code",
            "kind" => "apple_link",
            "challenge_id" => hidden(code_page.resp_body, "challenge_id"),
            "code" => code
          })
        )

      assert linked.status == 303
      {:ok, user, _session} = Comma.Accounts.validate_session(session_cookie!(linked))
      assert user["id"] == existing["id"]
      assert [%Identity{provider: "apple"}] = Comma.Repo.all(Identity)
    end
  end

  describe "account choice" do
    setup do
      {:ok, user} = Comma.Accounts.get_or_create_user_by_email("lin@example.com")
      {:ok, session} = Comma.Accounts.create_session(user["id"])
      %{user: user, token: session["token"]}
    end

    test "select_account offers to continue as the signed-in user",
         %{first_party: client, user: user, token: token} do
      {verifier, challenge} = pkce_pair()
      cookies = [{@session_cookie, token}]
      handle = stash!(client, challenge, cookies, %{"prompt" => "select_account"})

      page = login_page(handle, cookies)
      assert page.resp_body =~ "Continue as lin@example.com"
      assert page.resp_body =~ "Use another account"
      refute page.resp_body =~ ~s(name="email")

      # Resume accepts only the session that chose; another valid one cannot.
      {:ok, other} = Comma.Accounts.create_session(user["id"])
      assert resume_handle(handle, other["token"]).status == 400

      continued = post_login(form(page, %{"via" => "continue"}), cookies: cookies)
      assert continued.status == 303
      assert resume_handle(handle, other["token"]).status == 400
      assert redeem!(client, resume!(continued, token), verifier)["sub"] == user["id"]
    end

    test "prompt=login keeps the session but resumes only after a new sign-in",
         %{first_party: client, user: user, token: token} do
      {verifier, challenge} = pkce_pair()
      cookies = [{@session_cookie, token}]
      handle = stash!(client, challenge, cookies, %{"prompt" => "login"})

      # The GET ended nothing: canceling here leaves the user signed in.
      assert {:ok, _user, _session} = Comma.Accounts.validate_session(token)

      page = login_page(handle, cookies)
      assert page.resp_body =~ ~s(name="email")
      refute page.resp_body =~ "Continue as"
      # A provider's own browser session is no proof of a new sign-in.
      refute page.resp_body =~ "Continue with Google"
      refute page.resp_body =~ "Continue with Apple"
      refute page |> get_resp_header("content-security-policy") |> hd() =~ "accounts.google.com"

      for via <- ["continue", "google", "apple"] do
        rejected = post_login(form(page, %{"via" => via}), cookies: cookies)
        assert rejected.status == 400
        assert get_resp_header(rejected, "location") == []
      end

      assert resume_handle(handle, token).status == 400

      code_page =
        post_login(form(page, %{"via" => "email", "email" => "lin@example.com"}),
          cookies: cookies
        )

      assert_received {:login_code, "lin@example.com", code}

      signed_in =
        post_login(
          form(code_page, %{
            "via" => "code",
            "kind" => "email",
            "challenge_id" => hidden(code_page.resp_body, "challenge_id"),
            "code" => code
          }),
          cookies: cookies
        )

      fresh = session_cookie!(signed_in)
      assert fresh != token
      # The replaced session ends behind the CSRF-checked post.
      assert {:error, _revoked} = Comma.Accounts.validate_session(token)
      assert redeem!(client, resume!(signed_in, fresh), verifier)["sub"] == user["id"]
    end

    test "prompt=consent shows the consent page even for a first-party client",
         %{first_party: client, token: token} do
      {_verifier, challenge} = pkce_pair()
      cookies = [{@session_cookie, token}]

      signed_in = authorize(client, challenge, cookies, %{"prompt" => "consent"})
      assert signed_in.status == 200
      assert signed_in.resp_body =~ "Sign in to Monoid"

      handle = stash!(client, challenge, [], %{"prompt" => "consent"})
      logged_in = email_login!(handle, "lin@example.com")
      consent = resume!(logged_in, session_cookie!(logged_in))
      assert consent.status == 200
      assert consent.resp_body =~ ~s(name="decision")
    end

    test "a third-party client re-signs in or chooses the account, then still asks for consent",
         %{third_party: client, token: token} do
      cookies = [{@session_cookie, token}]

      {_verifier, challenge} = pkce_pair()
      handle = stash!(client, challenge, cookies, %{"prompt" => "login"})
      signed_in = email_login!(handle, "lin@example.com")
      consent = resume!(signed_in, session_cookie!(signed_in))
      assert consent.status == 200
      assert consent.resp_body =~ ~s(name="decision")

      {:ok, user} = Comma.Accounts.get_or_create_user_by_email("lin@example.com")
      {:ok, session} = Comma.Accounts.create_session(user["id"])
      cookies = [{@session_cookie, session["token"]}]
      {_verifier, challenge} = pkce_pair()
      handle = stash!(client, challenge, cookies, %{"prompt" => "select_account"})
      page = login_page(handle, cookies)
      continued = post_login(form(page, %{"via" => "continue"}), cookies: cookies)
      consent = resume!(continued, session["token"])
      assert consent.status == 200
      assert consent.resp_body =~ ~s(name="decision")
    end

    test "switching accounts ends the session before the form shows", %{
      first_party: client,
      token: token
    } do
      {_verifier, challenge} = pkce_pair()
      cookies = [{@session_cookie, token}]
      handle = stash!(client, challenge, cookies, %{"prompt" => "select_account"})
      page = login_page(handle, cookies)

      switched = post_login(form(page, %{"via" => "switch"}), cookies: cookies)
      assert switched.status == 303
      assert location!(switched) == @issuer <> "/oauth2/login?handle=" <> handle
      assert switched.resp_cookies[@session_cookie].max_age == 0
      assert {:error, _revoked} = Comma.Accounts.validate_session(token)

      form_page = login_page(handle)
      assert form_page.resp_body =~ ~s(name="email")
    end
  end

  ## Additional issuer

  describe "additional issuer" do
    @afk "https://auth.afk.test"

    setup do
      SystemsRuntime.put_env(:comma_web, :oauth_idp_additional_issuers, [@afk])
      # The primary issuer keeps the frontend login and the Comma brand.
      SystemsRuntime.put_env(:comma_web, :oauth_idp_hosted_login, false)
      SystemsRuntime.put_env(:comma_web, :oauth_idp_brand_name, "Comma")
      :ok
    end

    defp at(base, method, path, params, opts \\ []) do
      conn =
        case method do
          :get ->
            conn(:get, base <> path, params)

          :post ->
            conn(:post, base <> path, URI.encode_query(params))
            |> put_req_header("content-type", "application/x-www-form-urlencoded")
        end
        |> with_cookies(Keyword.get(opts, :cookies, []))

      case Keyword.get(opts, :origin) do
        nil -> conn
        origin -> put_req_header(conn, "origin", origin)
      end
      |> call()
    end

    defp stash_at!(base, client, challenge) do
      response =
        at(base, :get, "/oauth2/authorize", %{
          "response_type" => "code",
          "client_id" => client.id,
          "redirect_uri" => @redirect_uri,
          "scope" => "openid email profile",
          "state" => "opaque-state",
          "nonce" => "login-nonce",
          "code_challenge" => challenge,
          "code_challenge_method" => "S256"
        })

      assert response.status == 302
      location = location!(response)
      assert String.starts_with?(location, @afk <> "/oauth2/login?handle=")
      query(location)["handle"]
    end

    defp email_login_at!(base, handle, email) do
      page = at(base, :get, "/oauth2/login", %{"handle" => handle})
      assert page.status == 200

      code_page =
        at(base, :post, "/oauth2/login", form(page, %{"via" => "email", "email" => email}),
          origin: base
        )

      assert_received {:login_code, ^email, code}

      at(
        base,
        :post,
        "/oauth2/login",
        form(code_page, %{
          "via" => "code",
          "kind" => "email",
          "challenge_id" => hidden(code_page.resp_body, "challenge_id"),
          "code" => code
        }),
        origin: base
      )
    end

    defp redeem_at!(base, client, response, verifier) do
      %{"code" => code} = response |> location!() |> query()

      token =
        at(base, :post, "/oauth2/token", %{
          "grant_type" => "authorization_code",
          "client_id" => client.id,
          "code" => code,
          "redirect_uri" => @redirect_uri,
          "code_verifier" => verifier
        })

      assert token.status == 200
      id_token = Jason.decode!(token.resp_body)["id_token"]
      jwks = Jason.decode!(call(conn(:get, "/.well-known/jwks.json")).resp_body)["keys"]

      assert {true, jwt, _jws} =
               JOSE.JWT.verify_strict(JOSE.JWK.from_map(hd(jwks)), ["RS256"], id_token)

      jwt.fields
    end

    test "hosts its own branded login and signs id_tokens as itself", %{first_party: client} do
      {verifier, challenge} = pkce_pair()
      handle = stash_at!(@afk, client, challenge)

      page = at(@afk, :get, "/oauth2/login", %{"handle" => handle})
      assert page.resp_body =~ "with your AFK account"
      # The primary issuer keeps its configuration: no hosted page there.
      assert at(@issuer, :get, "/oauth2/login", %{"handle" => handle}).status == 404

      signed_in = email_login_at!(@afk, handle, "lin@example.com")
      assert signed_in.status == 303
      resume = location!(signed_in)
      assert String.starts_with?(resume, @afk <> "/oauth2/authorize?resume=")
      token = session_cookie!(signed_in)

      resumed =
        at(@afk, :get, "/oauth2/authorize", query(resume), cookies: [{@session_cookie, token}])

      assert resumed.status == 302
      claims = redeem_at!(@afk, client, resumed, verifier)
      {:ok, user, _session} = Comma.Accounts.validate_session(token)
      assert claims["iss"] == @afk
      assert claims["sub"] == user["id"]
      assert claims["aud"] == client.id
      assert claims["nonce"] == "login-nonce"
      assert claims["email_verified"] == true
    end

    test "a handle stashed at one issuer never continues at another", %{first_party: client} do
      SystemsRuntime.put_env(:comma_web, :oauth_idp_hosted_login, true)
      {verifier, challenge} = pkce_pair()
      handle = stash_at!(@afk, client, challenge)

      at_primary = at(@issuer, :get, "/oauth2/login", %{"handle" => handle})
      assert at_primary.status == 400
      assert at_primary.resp_body =~ "expired"

      page = at(@afk, :get, "/oauth2/login", %{"handle" => handle})
      email = form(page, %{"via" => "email", "email" => "lin@example.com"})
      assert at(@issuer, :post, "/oauth2/login", email, origin: @issuer).status == 400
      # The page's own origin check: a post from the other issuer is refused.
      assert at(@afk, :post, "/oauth2/login", email, origin: @issuer).status == 400

      signed_in = email_login_at!(@afk, handle, "lin@example.com")
      token = session_cookie!(signed_in)
      cookies = [{@session_cookie, token}]
      resume = query(location!(signed_in))

      crossed = at(@issuer, :get, "/oauth2/authorize", resume, cookies: cookies)
      assert crossed.status == 400
      assert get_resp_header(crossed, "location") == []

      # The refused resume did not burn the handle on its own issuer.
      resumed = at(@afk, :get, "/oauth2/authorize", resume, cookies: cookies)
      assert resumed.status == 302
      %{"code" => code} = resumed |> location!() |> query()

      # Its code is refused at the primary token endpoint, and burned.
      token_params = %{
        "grant_type" => "authorization_code",
        "client_id" => client.id,
        "code" => code,
        "redirect_uri" => @redirect_uri,
        "code_verifier" => verifier
      }

      mixed_up = at(@issuer, :post, "/oauth2/token", token_params)
      assert mixed_up.status == 400
      assert Jason.decode!(mixed_up.resp_body)["error"] == "invalid_grant"
      assert at(@afk, :post, "/oauth2/token", token_params).status == 400
    end

    test "a consent handle never settles at another issuer",
         %{third_party: client} do
      {:ok, user} = Comma.Accounts.get_or_create_user_by_email("lin@example.com")
      {:ok, session} = Comma.Accounts.create_session(user["id"])
      cookies = [{@session_cookie, session["token"]}]
      {_verifier, challenge} = pkce_pair()

      consent = authorize(client, challenge, cookies)
      assert consent.status == 200

      decision = %{
        "handle" => hidden(consent.resp_body, "handle"),
        "_csrf_token" => hidden(consent.resp_body, "_csrf_token"),
        "decision" => "approve"
      }

      crossed = at(@afk, :post, "/oauth2/authorize", decision, cookies: cookies, origin: @afk)
      assert crossed.status == 400
      assert get_resp_header(crossed, "location") == []

      approved = at("", :post, "/oauth2/authorize", decision, cookies: cookies, origin: @issuer)
      assert approved.status == 302
      assert String.starts_with?(location!(approved), @redirect_uri)
    end

    @tag database_isolation: "SERIALIZABLE"
    test "a Google grant started at one issuer never completes at another",
         %{first_party: client} do
      SystemsRuntime.put_env(:comma_web, :oauth_idp_hosted_login, true)
      {_verifier, challenge} = pkce_pair()
      handle = stash_at!(@afk, client, challenge)
      page = at(@afk, :get, "/oauth2/login", %{"handle" => handle})
      started = at(@afk, :post, "/oauth2/login", form(page, %{"via" => "google"}), origin: @afk)
      assert started.status == 303
      params = started |> location!() |> query()
      assert params["redirect_uri"] == @afk <> "/oauth2/login/google/callback"
      {grant_name, grant} = grant_cookie!(started)

      SystemsRuntime.put_env(:comma_core, :google_adapter_fake_credentials, %{
        "google-code" => %{
          "iss" => "https://accounts.google.com",
          "sub" => "google-lin-subject",
          "aud" => @google_client_id,
          "nonce" => params["nonce"],
          "email" => "lin@gmail.com",
          "email_verified" => true
        }
      })

      crossed =
        at(
          @issuer,
          :get,
          "/oauth2/login/google/callback",
          %{"code" => "google-code", "state" => params["state"]},
          cookies: [{grant_name, grant.value}]
        )

      assert crossed.status == 400
      refute Map.has_key?(crossed.resp_cookies, @session_cookie)
      refute_received {:google_authorization_code_exchange, _code, _opts}
    end
  end
end
