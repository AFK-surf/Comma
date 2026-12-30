defmodule CommaWeb.OauthIdpLogin do
  @moduledoc """
  Hosted login page of the OAuth/OIDC identity provider
  (docs/identity-security.md, "Hosted IdP login"). With
  `comma.web.oauth_idp.hosted_login` on, or on an additional issuer, a
  logged-out `GET /oauth2/authorize` sends the browser to
  `/oauth2/login?handle={handle}` on the issuer's own origin instead of the frontend's login page. The session cookie this page
  sets is the one the authorize endpoint reads, so a dedicated IdP origin
  (`auth.afk.surf`) needs no cross-site cookie.

  The page follows the consent page's HTML contract (`CommaWeb.OauthIdpConsent`):
  zero JS, every dynamic value escaped before it reaches a template, a
  deny-all CSP whose `form-action` lists only this origin, the configured
  providers, and the request's validated `redirect_uri`.

  Authority:

    * the page, its form posts and its provider callbacks are bound to the
      issuer origin the request was stashed at (`CommaWeb.OauthIdpIssuer`):
      a handle or provider grant from another issuer is an expired request;
    * the only input is the stashed logged-out request
      (`Comma.OauthIdp.AuthorizeRequests.fetch_anonymous/1`). The page never
      consumes it; the resume GET does, after the session cookie is set;
    * every form post needs a same-origin `Origin` and that request's own
      CSRF token;
    * Google and Apple redirects carry a one-time grant
      (`Comma.Auth.OneTimeCredentials`, purpose `oauth_idp_login`): its id is
      the provider `state`, its secret lives in a short-lived HttpOnly
      `__Host-` cookie per grant on this origin (tabs never share one). A callback
      without the browser's own cookie fails, so an attacker cannot finish a
      login in a victim's browser. Apple's cross-site `form_post` is relayed
      through a 60-second single-use server-side grant, so its code never
      appears in a URL;
    * a callback checks the stashed request again before it exchanges the
      provider code, so an expired request or disabled client creates and
      signs in no one;
    * account resolution is the providers' existing owner (`Comma.AuthChallenges`,
      `Comma.GoogleAuth`, `Comma.AppleAuth`). A first Apple login whose email
      matches an existing account needs that mailbox's code before it links.
      Google links an existing account at once only when Google is the
      authority for the address (`gmail.com`, `googlemail.com`, or the
      Workspace domain in `hd`, `Comma.Auth.GoogleEmailAuthority`); any other
      address needs the mailbox code. With `auto_create_users: false` no
      provider login creates an account;
    * the request's `prompt` is honored: with `login`, the page always asks
      for a new email-code sign-in and offers neither "continue as" nor
      Google or Apple, whose own browser sessions would answer without
      asking; a completed login
      (`login`) or an explicit account choice (`select_account`) is recorded
      on the request (`AuthorizeRequests.mark_authenticated/3`), and the
      resume GET accepts only that session.
  """

  import Plug.Conn

  require EEx

  alias Comma.Auth.OneTimeCredentials
  alias Comma.OauthIdp.AuthorizeRequests
  alias CommaWeb.OauthIdpConsent, as: Consent

  @login_path "/oauth2/login"
  @google_callback_path "/oauth2/login/google/callback"
  @apple_callback_path "/oauth2/login/apple/callback"
  @paths [@login_path, @google_callback_path, @apple_callback_path]

  @google_authorize_url "https://accounts.google.com/o/oauth2/v2/auth"
  @apple_authorize_url "https://appleid.apple.com/auth/authorize"

  @grant_purpose "oauth_idp_login"
  # The stashed request lives 600 s; a provider round trip cannot outlive it.
  @grant_ttl_seconds 600
  @relay_purpose "oauth_idp_apple_relay"
  @relay_ttl_seconds 60

  @max_field_bytes 4_096

  @external_resource Path.expand("../../priv/oauth_idp/login.html.eex", __DIR__)
  @external_resource Path.expand("../../priv/oauth_idp/login_code.html.eex", __DIR__)

  EEx.function_from_file(
    :defp,
    :login_template,
    Path.expand("../../priv/oauth_idp/login.html.eex", __DIR__),
    [:assigns]
  )

  EEx.function_from_file(
    :defp,
    :code_template,
    Path.expand("../../priv/oauth_idp/login_code.html.eex", __DIR__),
    [:assigns]
  )

  @doc """
  True when the IdP is on and this request's issuer hosts its own login
  page (`CommaWeb.OauthIdpIssuer.hosted_login?/1`).
  """
  @spec enabled?(Plug.Conn.t()) :: boolean()
  def enabled?(conn) do
    CommaWeb.OauthIdpEndpoints.enabled?() and
      CommaWeb.OauthIdpIssuer.hosted_login?(Consent.issuer_origin(conn))
  end

  @doc "Paths served by this module."
  @spec path?(String.t()) :: boolean()
  def path?(path), do: path in @paths

  @doc "The hosted login URL for a stashed logged-out handle, on this request's issuer."
  @spec login_url(Plug.Conn.t(), String.t()) :: String.t()
  def login_url(conn, handle) do
    Consent.issuer_origin(conn) <> @login_path <> "?" <> URI.encode_query(%{"handle" => handle})
  end

  ## GET /oauth2/login

  @spec show(Plug.Conn.t()) :: Plug.Conn.t()
  def show(conn) do
    case pending(conn, conn.query_params["handle"]) do
      {:ok, request, client} ->
        case Consent.current_user(conn) do
          {:ok, user} ->
            if login_prompt?(request),
              do: render_login(conn, request, client),
              else: render_login(conn, request, client, account: user)

          _signed_out ->
            render_login(conn, request, client)
        end

      :error ->
        Consent.render_error(conn, :expired)
    end
  end

  ## POST /oauth2/login

  @spec submit(Plug.Conn.t()) :: Plug.Conn.t()
  def submit(conn) do
    params = conn.body_params || %{}

    with :ok <- Consent.require_same_origin(conn),
         {:ok, request, client} <- pending(conn, params["handle"]),
         :ok <- check_csrf(params["_csrf_token"], request.csrf_token) do
      dispatch(conn, params["via"], params, request, client)
    else
      :error -> Consent.render_error(conn, :expired)
      _cross_origin_or_bad_csrf -> Consent.render_error(conn, :invalid)
    end
  end

  defp dispatch(conn, "email", params, request, client) do
    email = field(params["email"])

    case Comma.AuthChallenges.request_email_login(auth_attrs(conn, %{"email" => email})) do
      {:ok, %{"challenge_id" => challenge_id}} ->
        render_code(conn, request, client, "email", challenge_id, email)

      {:error, :invalid_email} ->
        render_login(conn, request, client,
          email: email,
          error: {"Enter a valid email address.", "请输入有效的邮箱地址。"}
        )

      other ->
        render_login(conn, request, client, email: email, error: failure_copy(other))
    end
  end

  defp dispatch(conn, "code", params, request, client) do
    kind = params["kind"]
    challenge_id = field(params["challenge_id"])
    email = field(params["email"])

    attrs =
      auth_attrs(conn, %{
        "challenge_id" => challenge_id,
        "code" => field(params["code"])
      })

    result =
      case kind do
        "google_link" -> Comma.GoogleAuth.verify_link(attrs)
        "apple_link" -> Comma.AppleAuth.verify_link(attrs)
        _email -> Comma.AuthChallenges.verify_email_login(attrs)
      end

    case result do
      {:ok, %{"token" => _token} = session} ->
        signed_in(conn, session, request)

      {:error, :disabled} ->
        render_login(conn, request, client, error: failure_copy({:error, :disabled}))

      other ->
        render_code(conn, request, client, code_kind(kind), challenge_id, email,
          error: code_failure_copy(other)
        )
    end
  end

  # `prompt=login` accepts only an email code (see `render_login/4`).
  defp dispatch(conn, via, _params, request, client) when via in ["google", "apple"] do
    if login_prompt?(request),
      do: Consent.render_error(conn, :invalid),
      else: start_provider_login(conn, via, request, client)
  end

  # "Continue as": records that the user chose this session, then the resume
  # GET consumes the handle and runs every session check (restricted,
  # ops-issued, guest, restricted email) itself. A `login` prompt never
  # accepts it.
  defp dispatch(conn, "continue", _params, request, client) do
    cond do
      login_prompt?(request) ->
        Consent.render_error(conn, :invalid)

      true ->
        case Consent.current_session(conn) do
          {:ok, _user, session} ->
            case AuthorizeRequests.mark_authenticated(
                   request.id,
                   session["id"],
                   "select_account",
                   Consent.issuer_origin(conn)
                 ) do
              :ok -> Consent.redirect_external(conn, resume_url(conn, request.id), 303)
              :error -> Consent.render_error(conn, :expired)
            end

          _signed_out ->
            render_login(conn, request, client)
        end
    end
  end

  # "Use another account": the browser's session ends before the form shows.
  defp dispatch(conn, "switch", _params, request, _client) do
    {conn, token} = CommaWeb.SessionCookie.fetch(conn)
    if is_binary(token), do: Comma.Accounts.revoke_session_token(token)

    conn
    |> CommaWeb.SessionCookie.clear_user()
    |> Consent.redirect_external(login_url(conn, request.id), 303)
  end

  defp dispatch(conn, _via, _params, _request, _client), do: Consent.render_error(conn, :invalid)

  defp start_provider_login(conn, "google", request, client) do
    with {:ok, client_id, _secret} <- Comma.GoogleAuth.hosted_client() do
      verifier = random_token(48)
      nonce = random_token(32)

      start_provider(
        conn,
        request,
        client,
        %{
          "provider" => "google",
          "nonce" => nonce,
          "code_verifier" => verifier,
          "redirect_uri" => callback_url(conn, @google_callback_path)
        },
        fn state ->
          @google_authorize_url <>
            "?" <>
            URI.encode_query(%{
              "client_id" => client_id,
              "redirect_uri" => callback_url(conn, @google_callback_path),
              "response_type" => "code",
              "scope" => "openid email profile",
              "state" => state,
              "nonce" => nonce,
              "code_challenge" => pkce_challenge(verifier),
              "code_challenge_method" => "S256",
              "prompt" => "select_account"
            })
        end
      )
    else
      _not_configured -> Consent.render_error(conn, :invalid)
    end
  end

  defp start_provider_login(conn, "apple", request, client) do
    with {:ok, client_id} <- Comma.AppleAuth.web_client_id() do
      nonce = random_token(32)

      context = %{
        "provider" => "apple",
        "nonce" => nonce,
        "issued_at" => SystemsClock.system_time(:second),
        "redirect_uri" => callback_url(conn, @apple_callback_path)
      }

      start_provider(conn, request, client, context, fn state ->
        @apple_authorize_url <>
          "?" <>
          URI.encode_query(%{
            "client_id" => client_id,
            "redirect_uri" => callback_url(conn, @apple_callback_path),
            "response_type" => "code",
            "response_mode" => "form_post",
            "scope" => "name email",
            "state" => state,
            "nonce" => nonce
          })
      end)
    else
      _not_configured -> Consent.render_error(conn, :invalid)
    end
  end

  defp start_provider(conn, request, client, context, authorize_url) do
    case OneTimeCredentials.issue(
           @grant_purpose,
           Map.merge(context, %{"handle" => request.id, "issuer" => Consent.issuer_origin(conn)}),
           @grant_ttl_seconds,
           remote_ip(conn)
         ) do
      {:ok, grant} ->
        conn
        |> put_resp_cookie(grant_cookie(grant.id), grant.secret, grant_cookie_options())
        |> CommaWeb.OauthIdpEndpoints.put_outcome(:login_redirect)
        |> Consent.redirect_external(authorize_url.(grant.id), 303)

      other ->
        render_login(conn, request, client, error: failure_copy(other))
    end
  end

  ## GET /oauth2/login/google/callback

  @spec google_callback(Plug.Conn.t()) :: Plug.Conn.t()
  def google_callback(conn) do
    params = conn.query_params

    provider_callback(conn, params, "google", @google_callback_path, fn conn, grant, code ->
      Comma.GoogleAuth.complete_hosted(
        auth_attrs(conn, %{
          "authorization_code" => code,
          "code_verifier" => grant["code_verifier"],
          "nonce" => grant["nonce"],
          "redirect_uri" => grant["redirect_uri"]
        })
      )
    end)
  end

  ## POST /oauth2/login/apple/callback

  @doc """
  Apple answers `response_mode=form_post` with a cross-site POST, which
  carries no `SameSite=Lax` cookie. This step keeps the fields in a
  60-second single-use grant and sends the browser to the same-origin GET
  below, a top-level navigation that does carry the grant cookie. The
  authorization code never appears in a URL.
  """
  @spec apple_form_post(Plug.Conn.t()) :: Plug.Conn.t()
  def apple_form_post(conn) do
    fields =
      (conn.body_params || %{})
      |> Map.take(["code", "state", "error"])
      |> Enum.filter(fn {_key, value} ->
        is_binary(value) and byte_size(value) <= @max_field_bytes
      end)
      |> Map.new()

    case OneTimeCredentials.issue(
           @relay_purpose,
           %{"fields" => fields},
           @relay_ttl_seconds,
           remote_ip(conn)
         ) do
      {:ok, relay} ->
        Consent.redirect_external(
          conn,
          callback_url(conn, @apple_callback_path) <>
            "?" <> URI.encode_query(%{"relay" => OneTimeCredentials.pack(relay)}),
          303
        )

      _unavailable ->
        Consent.render_error(conn, :error)
    end
  end

  ## GET /oauth2/login/apple/callback

  @spec apple_callback(Plug.Conn.t()) :: Plug.Conn.t()
  def apple_callback(conn) do
    with {:ok, id, secret} <- OneTimeCredentials.unpack(conn.query_params["relay"]),
         {:ok, %{"fields" => fields}} when is_map(fields) <-
           OneTimeCredentials.consume(@relay_purpose, id, secret) do
      provider_callback(conn, fields, "apple", @apple_callback_path, fn conn, grant, code ->
        Comma.AppleAuth.complete_web(
          auth_attrs(conn, %{
            "code" => code,
            "nonce" => grant["nonce"],
            "issued_at" => grant["issued_at"],
            "redirect_uri" => grant["redirect_uri"]
          })
        )
      end)
    else
      _invalid -> Consent.render_error(conn, :expired)
    end
  end

  # Takes the browser's grant for `state`, then re-checks the stashed request
  # before anything reaches the provider: an expired request or a disabled
  # client never exchanges a code or creates an account. The grant must have
  # been issued on this issuer, for this callback URL.
  defp provider_callback(conn, params, provider, callback_path, complete) do
    link_kind = provider <> "_link"

    with {:ok, conn, grant} <- take_grant(conn, params["state"], provider),
         :ok <- grant_target(conn, grant, callback_path),
         {:ok, request, client} <- pending(conn, grant["handle"]),
         # Defense in depth: no provider grant is issued under `prompt=login`.
         false <- login_prompt?(request) do
      code = field(params["code"])

      result =
        if is_binary(params["error"]) or code == "",
          do: {:error, :provider_canceled},
          else: complete.(conn, grant, code)

      provider_result(conn, request, client, link_kind, result)
    else
      {:error, conn} -> Consent.render_error(conn, :expired)
      :error -> Consent.render_error(conn, :expired)
      true -> Consent.render_error(conn, :invalid)
    end
  end

  # A grant issued on one issuer never completes on another: its issuer and
  # its provider redirect_uri must both be this request's.
  defp grant_target(conn, grant, callback_path) do
    if grant["issuer"] == Consent.issuer_origin(conn) and
         grant["redirect_uri"] == callback_url(conn, callback_path),
       do: :ok,
       else: {:error, conn}
  end

  # The grant is single-use and bound to this browser by its own cookie,
  # named after its `state`, so logins in several tabs never overwrite each
  # other; only this `state`'s cookie is read and cleared.
  defp take_grant(conn, state, provider) do
    case grant_cookie(state) do
      name when is_binary(name) ->
        conn = fetch_cookies(conn)
        secret = conn.req_cookies[name]
        conn = delete_resp_cookie(conn, name, Keyword.delete(grant_cookie_options(), :max_age))

        with true <- is_binary(secret),
             {:ok, %{"provider" => ^provider, "handle" => handle} = grant}
             when is_binary(handle) <- OneTimeCredentials.consume(@grant_purpose, state, secret) do
          {:ok, conn, grant}
        else
          _invalid -> {:error, conn}
        end

      nil ->
        {:error, conn}
    end
  end

  defp provider_result(conn, request, client, link_kind, result) do
    case result do
      {:ok, %{"token" => _token} = session} ->
        signed_in(conn, session, request)

      {:ok, %{"status" => "otp_required", "challenge_id" => challenge_id} = otp} ->
        render_code(conn, request, client, link_kind, challenge_id, otp["email"] || "")

      other ->
        render_login(conn, request, client, error: failure_copy(other))
    end
  end

  # A completed login is recorded on the request first, so the resume GET
  # accepts exactly this session. If the request expired meanwhile, the new
  # session is revoked at once. A different session the browser held before
  # ends here, behind the CSRF or provider-grant check, not on a GET.
  defp signed_in(conn, session, request) do
    # The client may have been disabled during the login: re-check it and
    # the request before the session reaches the browser.
    proven =
      with {:ok, _request, _client} <- pending(conn, request.id),
           do:
             AuthorizeRequests.mark_authenticated(
               request.id,
               session["session_id"],
               "login",
               Consent.issuer_origin(conn)
             )

    case proven do
      :ok ->
        {conn, previous} = CommaWeb.SessionCookie.fetch(conn)

        if is_binary(previous) and previous != session["token"],
          do: Comma.Accounts.revoke_session_token(previous)

        conn
        |> CommaWeb.SessionCookie.put_session(session)
        |> Consent.redirect_external(resume_url(conn, request.id), 303)

      :error ->
        Comma.Accounts.revoke_session_token(session["token"])
        Consent.render_error(conn, :expired)
    end
  end

  defp login_prompt?(request), do: "login" in AuthorizeRequests.prompt_values(request.prompt)

  ## Request custody

  # A handle is pending only on the issuer it was stashed at.
  defp pending(conn, handle) when is_binary(handle) do
    with {:ok, request} <-
           AuthorizeRequests.fetch_anonymous(handle, Consent.issuer_origin(conn)),
         %Boruta.Oauth.Client{} = client <- Comma.OauthIdp.Clients.get_client(request.client_id) do
      {:ok, request, client}
    else
      _expired_or_disabled -> :error
    end
  end

  defp pending(_conn, _handle), do: :error

  defp check_csrf(token, expected) when is_binary(token) do
    if Plug.Crypto.secure_compare(token, expected), do: :ok, else: :bad_csrf
  end

  defp check_csrf(_token, _expected), do: :bad_csrf

  ## Rendering — the escape boundary

  defp render_login(conn, request, client, opts \\ []) do
    # `prompt=login` accepts only a sign-in proven here and now: an email
    # code. A provider's own browser session would sign in without asking.
    fresh_only? = login_prompt?(request)
    google? = not fresh_only? and match?({:ok, _id, _secret}, Comma.GoogleAuth.hosted_client())
    apple? = not fresh_only? and Comma.AppleAuth.web_configured?()
    account = Keyword.get(opts, :account)

    zh =
      Comma.Locale.zh?(
        if account,
          do: Comma.Locale.resolve(account, conn),
          else: CommaWeb.PageLocale.resolve(conn)
      )

    html =
      login_template(
        Map.merge(base_assigns(conn, request, client, zh), %{
          google: google?,
          apple: apple?,
          account: account != nil,
          account_name: escape(account && (account["name"] || account["email"])),
          account_email: escape(account && account["email"]),
          account_initial:
            escape(account && Consent.initial(account["name"] || account["email"])),
          email: escape(Keyword.get(opts, :email) || ""),
          error: error_text(opts, zh)
        })
      )

    provider_urls =
      Enum.filter(
        [google? && @google_authorize_url, apple? && @apple_authorize_url],
        &is_binary/1
      )

    Consent.send_html(
      conn,
      200,
      html,
      Consent.csp_with_form_actions([request.redirect_uri | provider_urls])
    )
  end

  defp render_code(conn, request, client, kind, challenge_id, email, opts \\ []) do
    zh = Comma.Locale.zh?(CommaWeb.PageLocale.resolve(conn))

    html =
      code_template(
        Map.merge(base_assigns(conn, request, client, zh), %{
          kind: escape(kind),
          challenge_id: escape(challenge_id),
          email: escape(email),
          error: error_text(opts, zh),
          back_url: escape(login_url(conn, request.id))
        })
      )

    Consent.send_html(conn, 200, html, Consent.csp_with_form_actions([request.redirect_uri]))
  end

  defp base_assigns(conn, request, client, zh) do
    client_name = Consent.client_display_name(client, zh)
    brand = Consent.brand_name(conn)

    %{
      lang: escape(if zh, do: "zh-Hans", else: "en"),
      brand: escape(brand),
      brand_logo: brand == "Comma",
      client_name: escape(client_name),
      client_initial: escape(Consent.initial(client_name)),
      handle: escape(request.id),
      csrf_token: escape(request.csrf_token)
    }
  end

  defp code_kind(kind) when kind in ["google_link", "apple_link"], do: kind
  defp code_kind(_kind), do: "email"

  defp code_failure_copy({:error, :rate_limited, _retry_after}), do: rate_limited_copy()
  defp code_failure_copy({:error, :auth_unavailable}), do: unavailable_copy()

  defp code_failure_copy(_invalid),
    do: {"That code isn’t right or has expired. Check it and try again.", "验证码错误或已过期。请核对后重试。"}

  defp failure_copy({:error, :rate_limited, _retry_after}), do: rate_limited_copy()
  defp failure_copy({:error, :disabled}), do: {"This account is disabled.", "此账号已停用。"}

  defp failure_copy({:error, :signup_disabled}),
    do:
      {"There’s no account for this sign-in, and new accounts can’t be created here.",
       "未找到对应账号，且此处无法创建新账号。"}

  defp failure_copy({:challenge, _reason, _payload}),
    do:
      {"This sign-in needs an extra verification step. Try another way to sign in, or try again later.",
       "此次登录需要额外验证。请使用其他方式登录或稍后重试。"}

  defp failure_copy({:error, :apple_email_required}),
    do:
      {"Apple didn’t share a verified email address. Sign in with your email instead.",
       "Apple 未提供已验证的邮箱地址。请改用邮箱登录。"}

  defp failure_copy({:error, reason})
       when reason in [:identity_conflict, :provider_already_linked],
       do: {"That sign-in is already linked to a different account.", "此登录方式已关联其他账号。"}

  defp failure_copy({:error, :provider_canceled}),
    do: {"Sign-in was canceled. Choose a way to continue.", "已取消登录。请选择登录方式继续。"}

  defp failure_copy({:error, reason})
       when reason in [:google_provider_unavailable, :apple_provider_unavailable],
       do: unavailable_copy()

  defp failure_copy({:error, reason})
       when reason in [
              :invalid_google_credential,
              :invalid_apple_credential,
              :invalid_google_identity
            ],
       do: {"Sign-in didn’t complete. Try again.", "登录未完成，请重试。"}

  defp failure_copy(_other), do: unavailable_copy()

  defp rate_limited_copy,
    do: {"Too many attempts. Wait a few minutes, then try again.", "尝试次数过多。请等待几分钟后重试。"}

  defp unavailable_copy,
    do: {"Sign-in is unavailable right now. Try again in a moment.", "暂时无法登录，请稍后重试。"}

  defp error_text(opts, zh) do
    {en, chinese} = Keyword.get(opts, :error, {"", ""})
    escape(if zh, do: chinese, else: en)
  end

  defp escape(nil), do: ""
  defp escape(value), do: Consent.escape(value)

  ## Plumbing

  defp auth_attrs(conn, attrs) do
    Map.merge(attrs, %{
      "request_locale" => Comma.Locale.resolve(nil, conn),
      "remote_ip" => remote_ip(conn),
      "api_origin" => SystemsRuntime.get_env(:salix_web, :public_base_url),
      "platform" => "web",
      "client_kind" => "web",
      "client_platform" => "unknown"
    })
  end

  defp remote_ip(conn) do
    case :inet.ntoa(conn.remote_ip) do
      {:error, _reason} -> "unknown"
      address -> to_string(address)
    end
  end

  defp field(value) when is_binary(value) and byte_size(value) <= @max_field_bytes,
    do: String.trim(value)

  defp field(_value), do: ""

  defp callback_url(conn, path), do: Consent.issuer_origin(conn) <> path

  defp resume_url(conn, handle) do
    Consent.issuer_origin(conn) <> "/oauth2/authorize?" <> URI.encode_query(%{"resume" => handle})
  end

  # One cookie per grant: `__Host-` (Secure, Path=/, no Domain) keeps a
  # sibling subdomain from planting or shadowing it; plain HTTP development
  # uses a plain name. The suffix is the grant id's random part, checked
  # before it becomes a cookie name.
  defp grant_cookie(state) when is_binary(state) do
    prefix = @grant_purpose <> "_"
    suffix = String.replace_prefix(state, prefix, "")

    with true <- String.starts_with?(state, prefix),
         true <- suffix =~ ~r/\A[A-Za-z0-9_-]{16,64}\z/ do
      if cookie_secure?(),
        do: "__Host-comma_oauth_login_" <> suffix,
        else: "comma_oauth_login_" <> suffix
    else
      _invalid -> nil
    end
  end

  defp grant_cookie(_state), do: nil

  defp cookie_secure?,
    do: SystemsRuntime.get_env(:comma_web, :session_cookie, [])[:secure] != false

  defp grant_cookie_options do
    [
      http_only: true,
      secure: cookie_secure?(),
      same_site: "Lax",
      path: "/",
      max_age: @grant_ttl_seconds
    ]
  end

  defp random_token(bytes),
    do: Base.url_encode64(SystemsRuntime.Proc.random_bytes(bytes), padding: false)

  defp pkce_challenge(verifier),
    do: :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)
end
