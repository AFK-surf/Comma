defmodule CommaWeb.Router do
  require SystemsRuntime.Proc

  require Logger

  @moduledoc """
  Comma product HTTP API. Salix remains the shared runtime substrate.
  """

  use Plug.Router

  import Plug.Router,
    except: [
      get: 2,
      get: 3,
      post: 2,
      post: 3,
      put: 2,
      put: 3,
      patch: 2,
      patch: 3,
      delete: 2,
      delete: 3
    ]

  import CommaWeb.WorkspaceRoutes

  alias Comma.Workspaces
  alias Comma.Workspaces.Capabilities
  require SystemsClock

  @default_comma_sse_wait_ms 1_000
  @max_comma_sse_wait_ms 30_000
  @default_comma_sse_heartbeat_ms 15_000
  @conversation_unavailable_reasons [
    :invalid_conversation_binding,
    :invalid_salix_conversation,
    :invalid_salix_conversation_id,
    :invalid_salix_conversation_identity,
    :invalid_salix_conversation_pin,
    :invalid_salix_conversation_list,
    :invalid_salix_message_identity,
    :invalid_salix_participant_list,
    :invalid_salix_participant_page,
    :invalid_salix_router_participant,
    :projection_missing,
    :salix_conversation_projection_conflict,
    :salix_conversation_read_not_supported,
    :salix_conversation_write_not_supported,
    :salix_conversation_subscription_not_supported,
    :salix_participant_read_not_supported,
    :salix_participant_validation_incomplete,
    :salix_user_participant_not_supported
  ]
  @conversation_public_error_reasons [
    :not_found,
    :forbidden,
    :budget_exhausted,
    :invalid_conversation_title,
    :invalid_review_version,
    :invalid_task_status,
    :tool_not_allowed,
    :exists,
    :unsupported_for_kind,
    :model_not_allowed_by_org
  ]
  @conversation_public_billing_reasons ~w(
    account_inactive
    insufficient_credits
    missing_account
  )

  plug(SalixWeb.SecurityHeaders)
  # Before :match, so routing and every check below see the canonical path.
  plug(CommaWeb.LegacyPaths)
  plug(:match)
  plug(:auth_response_policy)
  plug(:oauth_idp_telemetry)
  plug(SystemsObservability.HTTPPlug, endpoint: :comma_product_api)
  plug(CommaWeb.CORS)
  plug(SystemsObservability.PodDrainGate)
  plug(CommaWeb.SessionLifecycleProtocol)
  plug(CommaWeb.Auth)
  plug(:mini_app_backend_body)
  plug(:station_mcp_body)

  # A composer attachment arrives as one multipart body: each read waits as long
  # as a part's (`read_upload_part/1`), not Plug's 15 s, so a slow uplink finishes.
  plug(Plug.Parsers,
    parsers: [:urlencoded, :json, {:multipart, length: 11_000_000, read_timeout: 60_000}],
    json_decoder: Jason,
    pass: [
      "application/json",
      "audio/mp4",
      "application/octet-stream",
      "image/heic",
      "image/heif",
      "image/tiff"
    ],
    body_reader: {__MODULE__, :cache_body, []}
  )

  plug(:dispatch)

  defp mini_app_backend_body(conn, opts),
    do: CommaWeb.MiniAppEndpoints.capture_backend_body(conn, opts)

  # The CFT MCP endpoint takes up to 12 MiB (`cft_vfs_write` of an 8 MiB file in
  # base64), above the JSON parser's default, so it reads its own body.
  defp station_mcp_body(%{method: "POST", request_path: "/v1/comma/stations/mcp"} = conn, _),
    do: CommaWeb.StationMcp.read_body(conn)

  defp station_mcp_body(conn, _opts), do: conn

  defp oauth_idp_login(conn, handler) do
    if CommaWeb.OauthIdpLogin.enabled?(conn) do
      with {:allow, conn} <- CommaWeb.OauthIdpEndpoints.rate_limit(conn, :authorize) do
        handler.(conn)
      end
    else
      CommaWeb.OauthIdpEndpoints.not_found(conn)
    end
  end

  defp oauth_idp_telemetry(conn, _opts) do
    CommaWeb.OauthIdpEndpoints.register_telemetry(conn)
  end

  defp auth_response_policy(conn, _opts) do
    cond do
      # The consent page is comma_web's only HTML surface, and HTML is what
      # content-rewriting intermediaries act on. `no-transform` (RFC 9111
      # §5.2.2.6) forbids them from rewriting the payload, on top of
      # `no-store` forbidding them to keep it.
      #
      # This is load-bearing, not hardening. On staging, Cloudflare's Email
      # Address Obfuscation rewrote the signed-in user's address into a
      # `[email protected]` placeholder and injected a decoder script
      # to restore it — which this page's own `default-src 'none'` CSP then
      # blocked, leaving the address permanently unreadable on the one
      # screen whose entire job is showing *which account* is about to be
      # handed to a third party. Cloudflare documents `no-transform` as an
      # opt-out, and because the directive is standard it also covers
      # proxies and CDNs we do not operate — which a per-zone dashboard rule
      # would not.
      #
      # Scoped to this path on purpose: /oauth2/token and /oauth2/userinfo
      # are JSON, which rewriting does not target, and RFC 6749 §5.1 pins
      # the token response's Cache-Control to `no-store`.
      CommaWeb.OauthIdpConsent.authorize_path?(conn.request_path) or
          CommaWeb.OauthIdpLogin.path?(conn.request_path) ->
        register_before_send(
          conn,
          &put_resp_header(&1, "cache-control", "no-store, no-transform")
        )

      String.starts_with?(conn.request_path, "/v1/comma/auth/") or
        String.starts_with?(conn.request_path, "/v1/comma/integrations/telegram/") or
        String.starts_with?(conn.request_path, "/v1/comma/integrations/linear/") or
        String.starts_with?(conn.request_path, "/v1/comma/integrations/line/") or
          String.starts_with?(conn.request_path, "/oauth2/") ->
        register_before_send(conn, &put_resp_header(&1, "cache-control", "no-store"))

      true ->
        conn
    end
  end

  get "/v1/comma/workspaces/:workspace_id/browsers", workspace_policy: :operation do
    CommaWeb.BrowserEndpoints.list(conn, workspace_id)
  end

  post "/v1/comma/workspaces/:workspace_id/browsers/clear-storage",
    workspace_policy: :operation do
    CommaWeb.BrowserEndpoints.clear_storage(conn, workspace_id)
  end

  post "/v1/comma/workspaces/:workspace_id/browsers/:agent_id/:session_id",
    workspace_policy: :operation do
    CommaWeb.BrowserEndpoints.command(conn, workspace_id, agent_id, session_id)
  end

  get "/v1/comma/workspaces/:workspace_id/browsers/:agent_id/:session_id/events",
    workspace_policy: :operation do
    CommaWeb.BrowserEndpoints.stream(conn, workspace_id, agent_id, session_id)
  end

  # Team Workspace settings writes (CommaWeb.TeamWorkspaceAdminGeneralEndpoints).
  patch "/v1/comma/workspaces/:workspace_id/team-admin/general", workspace_policy: :operation do
    CommaWeb.TeamWorkspaceAdminGeneralEndpoints.update_general(conn, workspace_id)
  end

  patch "/v1/comma/workspaces/:workspace_id/team-admin/models", workspace_policy: :operation do
    CommaWeb.TeamWorkspaceAdminGeneralEndpoints.update_models(conn, workspace_id)
  end

  get "/live" do
    send_json(conn, 200, %{status: "ok"})
  end

  get "/ready" do
    send_lifecycle_readiness(conn, :comma_product)
  end

  get "/health" do
    send_lifecycle_readiness(conn, :comma_product)
  end

  # Public Task Share reads. CommaWeb.Auth admits these paths without a session.
  get "/v1/comma/public/shares/:token" do
    CommaWeb.TaskShareEndpoints.summary(conn, token)
  end

  get "/v1/comma/public/shares/:token/messages" do
    CommaWeb.TaskShareEndpoints.messages(conn, token)
  end

  get "/v1/comma/public/shares/:token/document" do
    CommaWeb.TaskShareEndpoints.document(conn, token)
  end

  get "/v1/comma/public/shares/:token/attachments/:seq/:index" do
    CommaWeb.TaskShareEndpoints.attachment(conn, token, seq, index)
  end

  # Public External Email Guest Collaboration routes. CommaWeb.Auth admits
  # these paths without a Comma session.
  get "/v1/comma/public/collaborations/invites/:token" do
    CommaWeb.CollaborationGuestEndpoints.invite_preview(conn, token)
  end

  post "/v1/comma/public/collaborations/invites/:token/otp/request" do
    CommaWeb.CollaborationGuestEndpoints.request_otp(conn, token)
  end

  post "/v1/comma/public/collaborations/invites/:token/otp/verify" do
    CommaWeb.CollaborationGuestEndpoints.verify_otp(conn, token)
  end

  get "/v1/comma/public/collaborations/task" do
    CommaWeb.CollaborationGuestEndpoints.get_task(conn)
  end

  post "/v1/comma/public/collaborations/task/messages" do
    CommaWeb.CollaborationGuestEndpoints.post_message(conn)
  end

  get "/v1/comma/public/collaborations/task/events" do
    CommaWeb.CollaborationGuestEndpoints.events(conn)
  end

  get "/v1/comma/public/collaborations/task/files" do
    CommaWeb.CollaborationGuestEndpoints.list_files(conn)
  end

  post "/v1/comma/public/collaborations/task/files" do
    CommaWeb.CollaborationGuestEndpoints.upload_file(conn)
  end

  get "/v1/comma/public/collaborations/task/files/download" do
    CommaWeb.CollaborationGuestEndpoints.download_file(conn)
  end

  post "/v1/comma/public/collaborations/task/leave" do
    CommaWeb.CollaborationGuestEndpoints.leave(conn)
  end

  get "/v1/comma/public/collaborations/task/whiteboard" do
    CommaWeb.CollaborationGuestEndpoints.get_whiteboard(conn)
  end

  put "/v1/comma/public/collaborations/task/whiteboard" do
    CommaWeb.CollaborationGuestEndpoints.put_whiteboard(conn)
  end

  post "/v1/comma/public/collaborations/task/whiteboard/realtime-ticket" do
    CommaWeb.CollaborationGuestEndpoints.whiteboard_realtime_ticket(conn)
  end

  get "/v1/comma/public/collaborations/task/whiteboard/uploads/:name" do
    CommaWeb.CollaborationGuestEndpoints.whiteboard_upload(conn, name)
  end

  get "/v1/comma/public/collaborations/task/whiteboard/avatars/:user_id/:avatar_id" do
    CommaWeb.CollaborationGuestEndpoints.whiteboard_avatar(conn, user_id, avatar_id)
  end

  defp send_lifecycle_readiness(conn, surface) do
    lifecycle = Module.concat([Comma, PodLifecycle])

    case apply(lifecycle, :ready, [surface]) do
      :ok -> send_json(conn, 200, %{status: "ok"})
      {:error, reason} -> send_json(conn, 503, %{status: "not_ready", reason: reason})
    end
  end

  get "/v1/comma/billing/stripe/checkout/return" do
    send_billing_return_page(
      conn,
      conn.query_params["environment"],
      conn.query_params["status"] || "success"
    )
  end

  get "/v1/comma/billing/stripe/checkout/cancel" do
    send_billing_return_page(conn, conn.query_params["environment"], "cancel")
  end

  # OAuth/OIDC IdP machine endpoints (docs/identity-security.md).
  # Gated on the deployment flag: 404 until the surface is switched on.
  get "/.well-known/openid-configuration" do
    if CommaWeb.OauthIdpEndpoints.enabled?() do
      CommaWeb.OauthIdpEndpoints.discovery(conn)
    else
      CommaWeb.OauthIdpEndpoints.not_found(conn)
    end
  end

  get "/.well-known/jwks.json" do
    if CommaWeb.OauthIdpEndpoints.enabled?() do
      CommaWeb.OauthIdpEndpoints.jwks(conn)
    else
      CommaWeb.OauthIdpEndpoints.not_found(conn)
    end
  end

  get "/oauth2/authorize" do
    if CommaWeb.OauthIdpEndpoints.enabled?() do
      with {:allow, conn} <- CommaWeb.OauthIdpEndpoints.rate_limit(conn, :authorize) do
        CommaWeb.OauthIdpConsent.authorize(fetch_query_params(conn))
      end
    else
      CommaWeb.OauthIdpEndpoints.not_found(conn)
    end
  end

  post "/oauth2/authorize" do
    if CommaWeb.OauthIdpEndpoints.enabled?() do
      with {:allow, conn} <- CommaWeb.OauthIdpEndpoints.rate_limit(conn, :authorize) do
        CommaWeb.OauthIdpConsent.decide(conn)
      end
    else
      CommaWeb.OauthIdpEndpoints.not_found(conn)
    end
  end

  # Hosted IdP login (CommaWeb.OauthIdpLogin): 404 unless the IdP is on and
  # the request's issuer hosts its login page (`OauthIdpIssuer.hosted_login?/1`).
  get "/oauth2/login" do
    oauth_idp_login(conn, &CommaWeb.OauthIdpLogin.show(fetch_query_params(&1)))
  end

  post "/oauth2/login" do
    oauth_idp_login(conn, &CommaWeb.OauthIdpLogin.submit/1)
  end

  get "/oauth2/login/google/callback" do
    oauth_idp_login(conn, &CommaWeb.OauthIdpLogin.google_callback(fetch_query_params(&1)))
  end

  post "/oauth2/login/apple/callback" do
    oauth_idp_login(conn, &CommaWeb.OauthIdpLogin.apple_form_post/1)
  end

  get "/oauth2/login/apple/callback" do
    oauth_idp_login(conn, &CommaWeb.OauthIdpLogin.apple_callback(fetch_query_params(&1)))
  end

  post "/oauth2/token" do
    if CommaWeb.OauthIdpEndpoints.enabled?() do
      with {:allow, conn} <- CommaWeb.OauthIdpEndpoints.rate_limit(conn, :token) do
        CommaWeb.OauthIdpEndpoints.token(conn)
      end
    else
      CommaWeb.OauthIdpEndpoints.not_found(conn)
    end
  end

  get "/oauth2/userinfo" do
    if CommaWeb.OauthIdpEndpoints.enabled?() do
      CommaWeb.OauthIdpEndpoints.userinfo(conn)
    else
      CommaWeb.OauthIdpEndpoints.not_found(conn)
    end
  end

  get "/v1/comma/auth/captcha" do
    CommaWeb.AuthCaptcha.serve(conn)
  end

  post "/v1/comma/auth/registration/complete" do
    case Comma.Auth.Registration.complete(auth_request_attrs(conn)) do
      {:ok, result} -> send_auth_result(conn, 200, result)
      error -> auth_abuse_error(conn, error)
    end
  end

  post "/v1/comma/auth/apple/attempt" do
    case Comma.AppleAuth.start_attempt(auth_request_attrs(conn)) do
      {:ok, attempt} -> send_json(conn, 200, attempt)
      error -> apple_auth_error(conn, error)
    end
  end

  post "/v1/comma/auth/apple" do
    case Comma.AppleAuth.complete(auth_request_attrs(conn)) do
      {:ok, result} -> send_auth_result(conn, 200, result)
      error -> apple_auth_error(conn, error)
    end
  end

  post "/v1/comma/auth/apple/link/verify" do
    case Comma.AppleAuth.verify_link(conn.body_params || %{}) do
      {:ok, session} -> send_auth_result(conn, 200, session)
      error -> apple_auth_error(conn, error)
    end
  end

  post "/v1/comma/auth/watch/pairing" do
    with_session_management(conn, fn user, session ->
      case Comma.WatchPairing.create(user, session) do
        {:ok, grant} -> send_json(conn, 201, grant)
        {:error, :rate_limited, retry_after} -> send_rate_limited(conn, retry_after)
        {:error, :forbidden} -> send_error(conn, 403, :forbidden)
        {:error, _} -> send_error(conn, 503, :auth_unavailable)
      end
    end)
  end

  post "/v1/comma/auth/watch/exchange" do
    case Comma.WatchPairing.exchange(conn.body_params || %{}) do
      {:ok, session} -> send_auth_result(conn, 200, session)
      {:error, :invalid_watch_pairing} -> send_error(conn, 401, :invalid_watch_pairing)
      {:error, _} -> send_error(conn, 503, :auth_unavailable)
    end
  end

  post "/v1/comma/auth/email/login" do
    case Comma.AuthChallenges.request_email_login(auth_request_attrs(conn)) do
      {:ok, challenge} ->
        send_json(conn, 200, challenge)

      {:challenge, _reason, _payload} = challenge ->
        auth_abuse_error(conn, challenge)

      {:error, :invalid_email} ->
        send_error(conn, 400, :invalid_email)

      {:error, :rate_limited, retry_after} ->
        send_rate_limited(conn, retry_after)

      {:error, :provider_unavailable, retry_after} ->
        send_unavailable(conn, :email_delivery_unavailable, retry_after)

      {:error, reason}
      when reason in [:email_delivery_unavailable, :auth_not_configured, :auth_unavailable] ->
        send_error(conn, 503, :email_delivery_unavailable)

      error ->
        auth_abuse_error(conn, error)
    end
  end

  post "/v1/comma/auth/email/verify" do
    case Comma.AuthChallenges.verify_email_login(conn.body_params || %{}) do
      {:ok, session} -> send_auth_result(conn, 200, session)
      {:error, :invalid_verification_code} -> send_error(conn, 401, :invalid_verification_code)
      {:error, :rate_limited, retry_after} -> send_rate_limited(conn, retry_after)
      {:error, :disabled} -> send_error(conn, 403, :disabled)
      {:error, _internal_reason} -> send_error(conn, 503, :auth_unavailable)
    end
  end

  get "/v1/comma/auth/guest" do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> send_json(200, Comma.GuestMode.public_status())
  end

  # Guest mode is a web-only product surface: native and bearer clients still
  # require sign-in.
  post "/v1/comma/auth/guest" do
    case guest_web_only(conn, &Comma.GuestMode.create_guest(&1.body_params || %{})) do
      {:ok, session} ->
        send_auth_result(conn, 200, session)

      {:error, :guest_web_only} ->
        send_error(conn, 403, :guest_web_only)

      {:error, :guest_mode_disabled} ->
        send_error(conn, 404, :guest_mode_disabled)

      {:error, :guest_pow_invalid} ->
        send_error(conn, 400, :guest_pow_invalid)

      {:error, :guest_daily_limit} ->
        send_rate_limited(conn, seconds_until_utc_midnight(), :guest_rate_limited)

      {:error, _reason} ->
        send_error(conn, 503, :guest_mode_unavailable)
    end
  end

  post "/v1/comma/auth/guest/handoff" do
    with_user(conn, fn user, _session ->
      case guest_web_only(conn, fn _conn -> Comma.GuestMode.handoff(user) end) do
        {:ok, claim} ->
          conn
          |> put_resp_header("cache-control", "no-store")
          |> CommaWeb.SessionCookie.clear_user()
          |> CommaWeb.SessionCookie.put_guest_claim(claim)
          |> send_json(200, Map.take(claim, ["expires_at"]))

        {:error, :guest_web_only} ->
          send_error(conn, 403, :guest_web_only)

        {:error, :guest_only} ->
          send_error(conn, 403, :guest_only)

        {:error, :guest_already_imported} ->
          send_error(conn, 409, :guest_already_imported)

        {:error, _reason} ->
          send_error(conn, 503, :guest_mode_unavailable)
      end
    end)
  end

  post "/v1/comma/guest-imports" do
    with_user(conn, fn user, session ->
      # Only the web holds a guest claim, in its HttpOnly Cookie. It is
      # cleared after a redemption or a definitive rejection, and kept for a
      # retry after a transient failure.
      claim =
        if CommaWeb.ClientSurface.web_cookie?(conn),
          do: CommaWeb.SessionCookie.fetch_guest_claim(conn)

      cond do
        session["restricted"] == true ->
          send_error(conn, 403, :forbidden)

        not is_binary(claim) ->
          send_error(conn, 404, :guest_claim_invalid)

        true ->
          case Comma.GuestMode.redeem(user, claim) do
            {:ok, import} ->
              conn |> CommaWeb.SessionCookie.clear_guest_claim() |> send_json(202, import)

            {:error, :guest_claim_invalid} ->
              conn
              |> CommaWeb.SessionCookie.clear_guest_claim()
              |> send_error(404, :guest_claim_invalid)

            {:error, :guest_forbidden} ->
              send_error(conn, 403, :guest_forbidden)

            {:error, _reason} ->
              send_error(conn, 503, :guest_mode_unavailable)
          end
      end
    end)
  end

  get "/v1/comma/guest-imports/:import_id" do
    with_user(conn, fn user, _session ->
      case Comma.GuestMode.import_status(user, import_id) do
        {:ok, import} -> send_json(conn, 200, import)
        {:error, :not_found} -> send_error(conn, 404, :not_found)
      end
    end)
  end

  get "/v1/comma/public/im-guest/claims/:token" do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case CommaWeb.IMGuestIntegration.preview_claim(token) do
      {:ok, preview} -> send_json(conn, 200, preview)
      {:error, :im_guest_claim_invalid} -> send_error(conn, 404, :im_guest_claim_invalid)
    end
  end

  post "/v1/comma/public/im-guest/telegram-entry" do
    conn = put_resp_header(conn, "cache-control", "no-store")

    context = %{
      "remote_ip" => remote_ip_string(conn.remote_ip),
      "origin" => List.first(get_req_header(conn, "origin"))
    }

    case CommaWeb.IMGuestIntegration.issue_telegram_entry(conn.body_params || %{}, context) do
      {:ok, entry} ->
        send_json(conn, 200, entry)

      {:error, :rate_limited, retry_after} ->
        send_rate_limited(conn, retry_after)

      {:error, :captcha_rejected} ->
        send_error(conn, 403, :captcha_rejected)

      {:error, reason}
      when reason in [:captcha_unavailable, :im_guest_unavailable, :telegram_unavailable] ->
        send_error(conn, 403, reason)

      {:error, _reason} ->
        send_error(conn, 503, :im_guest_unavailable)
    end
  end

  post "/v1/comma/integrations/im-guest/claim" do
    with_user(conn, fn user, session ->
      case CommaWeb.IMGuestIntegration.redeem_claim(user, session, conn.body_params || %{}) do
        {:ok, result} ->
          send_json(conn, 200, result)

        {:error, :forbidden} ->
          send_error(conn, 403, :forbidden)

        {:error, :guest_forbidden} ->
          send_error(conn, 403, :guest_forbidden)

        {:error, :im_guest_claim_invalid} ->
          send_error(conn, 404, :im_guest_claim_invalid)

        {:error, {:channel_already_linked, provider}} ->
          send_json(conn, 409, %{"error" => "channel_already_linked", "provider" => provider})

        {:error, :workspace_provisioning} ->
          send_error(conn, 409, :workspace_provisioning)

        {:error, reason} when reason in [:imessage_link_busy, :telegram_link_busy] ->
          send_error(conn, 409, reason)

        {:error, :not_found} ->
          send_error(conn, 404, :not_found)

        {:error, _reason} ->
          send_error(conn, 503, :im_guest_unavailable)
      end
    end)
  end

  post "/v1/comma/auth/google/attempt" do
    case Comma.GoogleAuth.start_attempt(auth_request_attrs(conn)) do
      {:ok, attempt} -> send_json(conn, 200, attempt)
      {:error, :google_not_configured} -> send_error(conn, 503, :google_not_configured)
      {:error, :rate_limited, retry_after} -> send_rate_limited(conn, retry_after)
      {:error, _internal_reason} -> send_error(conn, 503, :auth_unavailable)
    end
  end

  post "/v1/comma/auth/google" do
    case Comma.GoogleAuth.complete(auth_request_attrs(conn)) do
      {:ok, result} ->
        send_auth_result(conn, 200, result)

      {:challenge, _reason, _payload} = challenge ->
        auth_abuse_error(conn, challenge)

      {:error, :invalid_google_attempt} ->
        send_error(conn, 401, :invalid_google_attempt)

      {:error, :invalid_google_credential} ->
        send_error(conn, 401, :invalid_google_credential)

      {:error, :invalid_google_identity} ->
        send_error(conn, 400, :invalid_google_identity)

      {:error, :google_provider_unavailable} ->
        send_error(conn, 503, :google_provider_unavailable)

      {:error, :disabled} ->
        send_error(conn, 403, :disabled)

      {:error, :signup_disabled} ->
        send_error(conn, 403, :signup_disabled)

      {:error, :rate_limited, retry_after} ->
        send_rate_limited(conn, retry_after)

      {:error, :provider_unavailable, retry_after} ->
        send_unavailable(conn, :email_delivery_unavailable, retry_after)

      {:error, reason}
      when reason in [:email_delivery_unavailable, :auth_not_configured, :auth_unavailable] ->
        send_error(conn, 503, :email_delivery_unavailable)

      {:error, reason} when reason in [:identity_conflict, :provider_already_linked] ->
        send_error(conn, 409, reason)

      {:error, :auth_abuse_unavailable} = error ->
        auth_abuse_error(conn, error)

      {:error, :invalid_abuse_challenge} = error ->
        auth_abuse_error(conn, error)

      {:error, {:rate_limited, _retry_after}} = error ->
        auth_abuse_error(conn, error)

      {:error, reason} ->
        send_error(conn, 400, reason)
    end
  end

  post "/v1/comma/auth/google/link/verify" do
    case Comma.GoogleAuth.verify_link(conn.body_params || %{}) do
      {:ok, session} ->
        send_auth_result(conn, 200, session)

      {:error, :invalid_verification_code} ->
        send_error(conn, 401, :invalid_verification_code)

      {:error, :rate_limited, retry_after} ->
        send_rate_limited(conn, retry_after)

      {:error, :auth_unavailable} ->
        send_error(conn, 503, :auth_unavailable)

      {:error, :disabled} ->
        send_error(conn, 403, :disabled)

      {:error, :google_link_changed} ->
        send_error(conn, 409, :google_link_changed)

      {:error, reason} when reason in [:identity_conflict, :provider_already_linked] ->
        send_error(conn, 409, reason)

      {:error, reason} ->
        send_error(conn, 400, reason)
    end
  end

  post "/v1/comma/auth/telegram-miniapp" do
    if CommaWeb.ClientSurface.web_cookie?(conn) do
      {conn, cookie_token} = CommaWeb.SessionCookie.fetch_browser(conn)

      case CommaWeb.TelegramMiniAppAuth.complete(conn.body_params || %{}, cookie_token) do
        {:ok, :existing, session} ->
          send_json(conn, 200, session)

        {:ok, :issued, session} ->
          conn =
            if conn.assigns[:comma_cookie_kind] == :user,
              do: CommaWeb.SessionCookie.clear_user(conn),
              else: conn

          send_auth_result(conn, 201, session, :panel)

        {:error, :account_mismatch} ->
          send_error(conn, 409, :account_mismatch)

        {:error, _reason} ->
          send_error(conn, 401, :invalid_telegram_miniapp_login)
      end
    else
      send_error(conn, 401, :invalid_telegram_miniapp_login)
    end
  end

  get "/v1/comma/auth/ssh-keys" do
    with_session_management(conn, fn user, _session ->
      send_json(conn, 200, %{"data" => Comma.Accounts.SSHIdentities.list(user["id"])})
    end)
  end

  delete "/v1/comma/auth/ssh-keys/:id" do
    with_session_management(conn, fn user, _session ->
      case Comma.Accounts.SSHIdentities.revoke(user["id"], id) do
        :ok -> send_json(conn, 200, %{"ok" => true})
        {:error, :not_found} -> send_error(conn, 404, :not_found)
      end
    end)
  end

  get "/v1/comma/auth/sessions" do
    with_session_management(conn, fn user, _session ->
      case Comma.Accounts.list_sessions(user["id"],
             limit: parse_int(conn.query_params["limit"], 50),
             cursor: conn.query_params["cursor"]
           ) do
        {:ok, page} -> send_json(conn, 200, page)
        {:error, :invalid_cursor} -> send_error(conn, 400, :invalid_cursor)
        {:error, reason} -> send_error(conn, 400, reason)
      end
    end)
  end

  get "/v1/comma/auth/session" do
    with_user(conn, fn user, session ->
      CommaProduct.Telemetry.emit_client_session(
        List.first(get_req_header(conn, "x-comma-client")),
        :session
      )

      send_json(conn, 200, %{
        "expires_at" => session["expires_at"],
        "session_id" => session["id"],
        "user" => Map.take(user, ["id", "email", "name", "status", "kind"])
      })
    end)
  end

  # The desktop App reports that its user is at the computer. Proactive
  # reminders then stay in the App instead of also reaching Telegram/WeChat.
  post "/v1/comma/auth/session/activity" do
    with_user(conn, fn _user, session ->
      case Comma.Accounts.touch_session_active(session) do
        :ok ->
          CommaProduct.Telemetry.emit_client_session(
            List.first(get_req_header(conn, "x-comma-client")),
            :activity
          )

          send_json(conn, 200, %{"ok" => true})

        {:error, reason} ->
          send_error(conn, 403, reason)
      end
    end)
  end

  get "/v1/comma/me/profile" do
    with_profile_management(conn, fn user, _session ->
      case Comma.ProfileAvatar.get(user["id"]) do
        {:ok, profile} -> send_json(conn, 200, profile)
        {:error, reason} -> send_profile_error(conn, reason)
      end
    end)
  end

  patch "/v1/comma/me/profile" do
    with_profile_management(conn, fn user, _session ->
      case Comma.ProfileAvatar.update(user["id"], conn.body_params || %{}) do
        {:ok, profile} -> send_json(conn, 200, profile)
        {:error, reason} -> send_profile_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/me/desktop-flags" do
    with_profile_management(conn, fn user, _session ->
      case Comma.DesktopFeatureFlags.update_personal(user, conn.body_params) do
        :ok ->
          send_json(conn, 200, %{
            ok: true,
            proactivity_enabled: Comma.Proactivity.Availability.enabled_for?(user),
            point_to_ask_enabled: Comma.PointToAsk.Availability.enabled_for?(user),
            home_spaces_enabled: true
          })

        {:error, :forbidden} ->
          send_error(conn, 403, :forbidden)

        {:error, :invalid} ->
          send_error(conn, 400, :invalid)
      end
    end)
  end

  put "/v1/comma/me/avatar" do
    with_profile_management(conn, fn user, _session ->
      case Comma.ProfileAvatar.upload(user["id"], (conn.body_params || %{})["avatar"]) do
        {:ok, profile} -> send_json(conn, 200, profile)
        {:error, reason} -> send_profile_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/me/avatar/:avatar_id" do
    with_profile_management(conn, fn user, _session ->
      case Comma.ProfileAvatar.fetch(user["id"], avatar_id) do
        {:ok, content_type, body} ->
          conn
          |> put_resp_header("cache-control", "private, max-age=31536000, immutable")
          |> put_resp_content_type(content_type)
          |> send_resp(200, body)

        {:error, reason} ->
          send_profile_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/me/avatar" do
    with_profile_management(conn, fn user, _session ->
      case Comma.ProfileAvatar.delete(user["id"]) do
        {:ok, profile} -> send_json(conn, 200, profile)
        {:error, reason} -> send_profile_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/me/task-panel-dismissals" do
    with_session_management(conn, fn user, _session ->
      task_panel_result(conn, Comma.TaskPanelDismissals.list(user["id"]))
    end)
  end

  post "/v1/comma/me/task-panel-dismissals" do
    with_session_management(conn, fn user, _session ->
      dismissals = (conn.body_params || %{})["dismissals"]
      task_panel_result(conn, Comma.TaskPanelDismissals.dismiss(user["id"], dismissals))
    end)
  end

  get "/v1/comma/me/synchronicity/status" do
    with_profile_management(conn, fn user, _session ->
      case Comma.Synchronicity.status(user["id"]) do
        {:ok, status} -> send_json(conn, 200, status)
        {:error, reason} -> synchronicity_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/me/team-workspace-invitations" do
    with_profile_management(conn, fn user, _session ->
      if is_binary(user["email"]) and user["email"] != "" and
           not Comma.GuestMode.guest_email?(user["email"]) do
        _ =
          Comma.Ports.CftBridge.claim_pending_bindings(user["id"], String.downcase(user["email"]))
      end

      {:ok, payload} = Comma.TeamWorkspaces.list_visible_invitations(user)
      send_json(conn, 200, payload)
    end)
  end

  get "/v1/comma/me/team-workspaces/slug-availability" do
    with_profile_management(conn, fn user, _session ->
      # Guest sessions never reach here: `CommaWeb.GuestRoutes` does not list this path.
      slug = fetch_query_params(conn).query_params["slug"]

      with :ok <- team_workspace_create_available(user),
           true <- is_binary(slug) and byte_size(slug) <= 256,
           {:ok, %{slug: normalized, available: available, reason: reason}} <-
             Comma.Ports.CftBridge.check_org_slug_availability(user["id"], slug) do
        send_json(conn, 200, %{
          "slug" => normalized,
          "available" => available,
          "reason" => reason && Atom.to_string(reason)
        })
      else
        false ->
          send_error(conn, 400, :invalid_slug)

        {:error, :team_workspaces_unavailable} ->
          send_error(conn, 403, :team_workspaces_unavailable)

        {:error, :rate_limited} ->
          send_rate_limited(conn, 2)

        {:error, :rate_limiter_unavailable} ->
          send_error(conn, 503, :rate_limiter_unavailable)

        {:error, :bft_subsystem_unavailable} ->
          send_error(conn, 503, :bft_subsystem_unavailable)

        {:error, reason} ->
          comma_error(conn, reason)
      end
    end)
  end

  # A registered User creates a self-serve Comma for Teams Organization and
  # their own Team Workspace in it (`Comma.TeamWorkspaces.create_self_serve/2`).
  # A retry with the same idempotency key returns the same Organization.
  post "/v1/comma/me/team-workspaces" do
    with_profile_management(conn, fn user, _session ->
      body = conn.body_params || %{}

      params = %{
        name: body["name"],
        slug: body["slug"],
        idempotency_key:
          body["idempotency_key"] || conn |> get_req_header("idempotency-key") |> List.first()
      }

      with :ok <- team_workspace_create_available(user),
           {:ok, principal} <-
             CommaWeb.TeamWorkspaceAdminAuth.verified_principal(user["id"], "comma_client"),
           {:ok, created} <- Comma.TeamWorkspaces.create_self_serve(principal, params) do
        send_json(conn, 201, created)
      else
        {:error, reason} -> self_serve_team_workspace_error(conn, reason)
      end
    end)
  end

  # Team Workspace member writes: one CFT call authorizes and writes.
  post "/v1/comma/workspaces/:workspace_id/team-admin/seats/checkout",
    workspace_policy: :operation do
    CommaWeb.TeamWorkspaceSeatEndpoints.checkout(conn, workspace_id)
  end

  patch "/v1/comma/workspaces/:workspace_id/team-admin/seats", workspace_policy: :operation do
    CommaWeb.TeamWorkspaceSeatEndpoints.change(conn, workspace_id)
  end

  post "/v1/comma/workspaces/:workspace_id/team-admin/seats/portal",
    workspace_policy: :operation do
    CommaWeb.TeamWorkspaceSeatEndpoints.portal(conn, workspace_id)
  end

  post "/v1/comma/workspaces/:workspace_id/team-admin/members", workspace_policy: :operation do
    CommaWeb.TeamWorkspaceAdminMemberEndpoints.invite(conn, workspace_id)
  end

  patch "/v1/comma/workspaces/:workspace_id/team-admin/members/:bft_user_id/role",
    workspace_policy: :operation do
    CommaWeb.TeamWorkspaceAdminMemberEndpoints.update_role(conn, workspace_id, bft_user_id)
  end

  patch "/v1/comma/workspaces/:workspace_id/team-admin/members/:bft_user_id/cap",
    workspace_policy: :operation do
    CommaWeb.TeamWorkspaceAdminMemberEndpoints.update_cap(conn, workspace_id, bft_user_id)
  end

  delete "/v1/comma/workspaces/:workspace_id/team-admin/members/:bft_user_id/binding",
    workspace_policy: :operation do
    CommaWeb.TeamWorkspaceAdminMemberEndpoints.unbind(conn, workspace_id, bft_user_id)
  end

  delete "/v1/comma/workspaces/:workspace_id/team-admin/members/:bft_user_id",
    workspace_policy: :operation do
    CommaWeb.TeamWorkspaceAdminMemberEndpoints.remove(conn, workspace_id, bft_user_id)
  end

  # Personal links to Comma for Teams organizations (`BridgeForTeams.PersonalBridge`).
  get "/v1/comma/me/cft-personal-links" do
    with_profile_management(conn, fn user, _session ->
      CommaWeb.CftPersonalLinkEndpoints.list(conn, user["id"])
    end)
  end

  post "/v1/comma/me/cft-personal-links/requests" do
    with_profile_management(conn, fn user, _session ->
      CommaWeb.CftPersonalLinkEndpoints.start(conn, user["id"])
    end)
  end

  post "/v1/comma/me/cft-personal-links" do
    with_profile_management(conn, fn user, _session ->
      CommaWeb.CftPersonalLinkEndpoints.complete(conn, user["id"])
    end)
  end

  delete "/v1/comma/me/cft-personal-links/:org_id" do
    with_profile_management(conn, fn user, _session ->
      CommaWeb.CftPersonalLinkEndpoints.unlink(conn, user["id"], org_id)
    end)
  end

  post "/v1/comma/me/team-workspace-invitations/:binding_id/accept" do
    with_profile_management(conn, fn user, _session ->
      version = (conn.body_params || %{})["binding_version"]

      case Comma.TeamWorkspaces.accept_visible_invitation(user, binding_id, version) do
        {:ok, workspace} ->
          send_json(conn, 200, %{"workspace" => workspace})

        {:error, {:team_seat_limit_reached, details}} ->
          send_json(conn, 402, Map.put(details, :error, "team_seat_limit_reached"))

        {:error, :stale_binding_version} ->
          send_error(conn, 409, :stale_binding_version)

        {:error, :bft_subsystem_unavailable} ->
          send_error(conn, 503, :bft_subsystem_unavailable)

        {:error, reason} ->
          comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/me/team-workspace-invitations/:binding_id/decline" do
    with_profile_management(conn, fn user, _session ->
      version = (conn.body_params || %{})["binding_version"]

      case Comma.TeamWorkspaces.decline_invitation(user["id"], binding_id, version) do
        :ok ->
          send_json(conn, 200, %{"status" => "declined"})

        {:error, :stale_binding_version} ->
          send_error(conn, 409, :stale_binding_version)

        {:error, :bft_subsystem_unavailable} ->
          send_error(conn, 503, :bft_subsystem_unavailable)

        {:error, reason} ->
          comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/team-admin/overview", workspace_policy: :operation do
    CommaWeb.TeamWorkspaceAdminEndpoints.overview(conn, workspace_id)
  end

  get "/v1/comma/workspaces/:workspace_id/team-admin/members", workspace_policy: :operation do
    CommaWeb.TeamWorkspaceAdminEndpoints.members(conn, workspace_id)
  end

  get "/v1/comma/workspaces/:workspace_id/team-admin/icon", workspace_policy: :operation do
    CommaWeb.TeamWorkspaceAdminEndpoints.icon(conn, workspace_id)
  end

  get "/v1/comma/workspaces/:workspace_id/team-colleagues", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.TeamWorkspaces.list_colleagues(user, session, workspace_id) do
        {:ok, payload} -> send_json(conn, 200, payload)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  # A colleague's avatar on People, before the account connects to them.
  get "/v1/comma/workspaces/:workspace_id/team-colleagues/:colleague_workspace_id/avatar/:avatar_id",
    workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.colleague_avatar(
      conn,
      workspace_id,
      colleague_workspace_id,
      avatar_id
    )
  end

  # The CFT org icon of the caller's own Team Workspace. The workspace list
  # sends only `org_icon_url` (versioned by `?v=<org_icon_hash>`), never the
  # icon bytes.
  get "/v1/comma/workspaces/:workspace_id/org-icon", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.TeamWorkspaces.org_icon(user, session, workspace_id) do
        {:ok, %{content_type: content_type, body: body, etag: etag}} ->
          quoted = ~s("#{etag}")
          conn = Plug.Conn.fetch_query_params(conn)

          cache_control =
            if conn.query_params["v"] == etag,
              do: "private, max-age=86400",
              else: "private, no-cache"

          conn =
            conn
            |> put_resp_header("cache-control", cache_control)
            |> put_resp_header("etag", quoted)
            |> put_resp_header("x-content-type-options", "nosniff")

          if quoted in (conn |> get_req_header("if-none-match") |> Enum.flat_map(&etag_list/1)) do
            send_resp(conn, 304, "")
          else
            conn |> put_resp_content_type(content_type, nil) |> send_resp(200, body)
          end

        {:error, :org_icon_unsupported} ->
          send_error(conn, 404, :org_icon_unsupported)

        {:error, :bft_subsystem_unavailable} ->
          send_error(conn, 503, :bft_subsystem_unavailable)

        {:error, reason} ->
          comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/team-colleagues/connect",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      target_ws_id =
        (conn.body_params || %{})["colleague_workspace_id"] ||
          (conn.body_params || %{})["target_workspace_id"] ||
          (conn.body_params || %{})["workspace_id"]

      case Comma.TeamWorkspaces.connect_colleague(user, session, workspace_id, target_ws_id) do
        {:ok, grant} -> send_json(conn, 200, %{"grant" => grant})
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  # "Leave workspace": the account leaves the Team Workspace's org in CFT,
  # which suspends the Workspace (its data stays for a re-invite).
  post "/v1/comma/workspaces/:workspace_id/leave", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case CommaWeb.TeamWorkspaceAdminAuth.leave_client(user, session, workspace_id) do
        {:ok, left} ->
          send_json(conn, 200, %{
            "status" => left.status,
            "org_id" => left.org_id,
            "workspace_id" => left.workspace_id,
            "binding_version" => left.binding_version,
            "sync" => left.sync
          })

        {:error, reason} ->
          {status, code} = CommaWeb.TeamWorkspaceAdminAuth.http_error(reason)
          send_error(conn, status, code)
      end
    end)
  end

  post "/v1/comma/me/recordings/transcribe" do
    with_profile_management(conn, fn _user, _session ->
      CommaWeb.RecordingTranscription.call(conn)
    end)
  end

  post "/v1/comma/me/dictation/tickets" do
    with_profile_management(conn, fn user, _session ->
      CommaWeb.DictationSocket.ticket(conn, user)
    end)
  end

  get "/v1/comma/dictation" do
    CommaWeb.DictationSocket.upgrade(conn)
  end

  put "/v1/comma/me/synchronicity/devices/current" do
    with_profile_management(conn, fn user, _session ->
      params = conn.body_params || %{}

      case Comma.Synchronicity.enroll_device(
             user["id"],
             params["nk"],
             params["label"],
             workspace_id: params["workspace_id"]
           ) do
        {:ok, device} -> send_json(conn, 200, device)
        {:error, reason} -> synchronicity_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/auth/logout" do
    with_user(conn, fn _user, _session ->
      :ok = Comma.Accounts.revoke_session_token(presented_token(conn))

      conn
      |> maybe_clear_web_session_cookie()
      |> send_json(200, %{"signed_out" => true})
    end)
  end

  delete "/v1/comma/auth/sessions/:id" do
    with_session_management(conn, fn user, _session ->
      :ok = Comma.Accounts.revoke_session(user["id"], id)
      send_json(conn, 200, %{"revoked" => true})
    end)
  end

  post "/v1/comma/auth/sessions/revoke-all" do
    with_session_management(conn, fn user, session ->
      keep_current? = (conn.body_params || %{})["keep_current"] == true

      opts =
        if keep_current?,
          do: [except_session_id: session["id"]],
          else: []

      {:ok, count} = Comma.Accounts.revoke_all_sessions(user["id"], opts)
      send_json(conn, 200, %{"revoked_count" => count})
    end)
  end

  # The signed-in User deletes their own account (`Comma.AccountDeletion`):
  # first a code to the account email, then the deletion with it, which signs
  # out everywhere and deletes after seven days unless they sign in again.
  post "/v1/comma/me/account-deletion/code" do
    with_session_management(conn, fn user, _session ->
      case Comma.AccountDeletion.request_code(user["id"], auth_request_attrs(conn)) do
        {:ok, challenge} -> send_json(conn, 200, Map.take(challenge, ["challenge_id", "code"]))
        {:error, reason} -> account_deletion_error(conn, reason)
        {:error, reason, retry_after} -> account_deletion_error(conn, reason, retry_after)
      end
    end)
  end

  post "/v1/comma/me/account-deletion" do
    with_session_management(conn, fn user, _session ->
      case Comma.AccountDeletion.schedule(user["id"], conn.body_params || %{}) do
        {:ok, scheduled_at} ->
          conn
          |> maybe_clear_web_session_cookie()
          |> send_json(200, %{
            "deleted" => true,
            "deletion_scheduled_at" => DateTime.to_iso8601(scheduled_at)
          })

        {:error, reason} ->
          account_deletion_error(conn, reason)

        {:error, reason, retry_after} ->
          account_deletion_error(conn, reason, retry_after)
      end
    end)
  end

  # The signed-in User changes their login email (`Comma.EmailChange`): a code
  # to the account email, then a code to the new email, then the change.
  post "/v1/comma/me/email-change/code" do
    with_session_management(conn, fn user, _session ->
      Comma.EmailChange.request_current_code(user["id"], auth_request_attrs(conn))
      |> send_email_change_challenge(conn)
    end)
  end

  post "/v1/comma/me/email-change/new-email-code" do
    with_session_management(conn, fn user, _session ->
      attrs = auth_request_attrs(conn)

      Comma.EmailChange.request_new_code(user["id"], attrs)
      |> send_email_change_challenge(conn)
    end)
  end

  post "/v1/comma/me/email-change" do
    with_session_management(conn, fn user, _session ->
      case Comma.EmailChange.confirm(user["id"], conn.body_params || %{}) do
        {:ok, changed} -> send_json(conn, 200, %{"user" => changed})
        {:error, reason} -> email_change_error(conn, reason)
        {:error, reason, retry_after} -> email_change_error(conn, reason, retry_after)
      end
    end)
  end

  post "/v1/comma/billing/stripe/webhook" do
    payload = conn.assigns[:raw_body] || ""
    signature_header = conn |> get_req_header("stripe-signature") |> List.first() || ""

    case BillingStripe.handle_webhook(payload, signature_header) do
      {:ok, %{event: event}} ->
        CommaWeb.CheckoutAnalytics.webhook(event)
        send_json(conn, 200, %{"received" => true})

      {:ok, _result} ->
        send_json(conn, 200, %{"received" => true})

      {:error, reason} ->
        stripe_webhook_error(conn, reason)
    end
  end

  # App Store Server Notifications V2. The body only names a transaction;
  # BillingApple reads it from the App Store before recording anything.
  # A non-2xx answer makes Apple deliver the notification again.
  post "/v1/comma/billing/apple/notifications" do
    case BillingApple.handle_notification(conn.body_params || %{}, &billing_owner_email/1) do
      {:ok, _result} ->
        send_json(conn, 200, %{"received" => true})

      {:error, reason}
      when reason in [
             :invalid_apple_notification,
             :invalid_jws,
             :apple_account_unknown,
             :apple_bundle_mismatch,
             :apple_unpaid_transaction,
             :apple_product_type_mismatch,
             :apple_sandbox_not_allowed,
             :apple_family_shared_not_allowed
           ] ->
        # Delivering these again cannot change the result.
        Logger.warning("apple notification not recorded: #{inspect(reason)}")
        send_json(conn, 200, %{"received" => true})

      {:error, :apple_not_configured} ->
        send_error(conn, 503, :apple_not_configured)

      {:error, reason} ->
        Logger.error("apple notification failed: #{inspect(reason)}")
        send_error(conn, 500, :apple_notification_failed)
    end
  end

  get "/v1/comma/admin/compute/agent-vmm/overview" do
    with_admin_query(conn, fn ->
      tenant_id = conn.query_params["tenant_id"]

      case SalixStore.AgentVMMAdminProjection.overview(tenant_id || "", %{}) do
        {:ok, overview} -> send_json(conn, 200, overview)
        {:error, reason} -> agent_vmm_query_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/admin/compute/agent-vmm/nodes" do
    with_admin_query(conn, fn ->
      tenant_id = conn.query_params["tenant_id"] || ""
      filters = agent_vmm_filters(conn.query_params)

      with {:ok, cursor} <-
             decode_agent_vmm_cursor(conn.query_params["cursor"], tenant_id, filters),
           {:ok, page} <-
             SalixStore.AgentVMMAdminProjection.page_nodes(
               tenant_id,
               filters,
               cursor,
               min(max(parse_int(conn.query_params["limit"], 50), 1), 50)
             ),
           {:ok, next_cursor} <-
             encode_agent_vmm_cursor(page.next_cursor, tenant_id, filters) do
        send_json(conn, 200, %{
          "data" => page.nodes,
          "next_cursor" => next_cursor,
          "has_more" => not is_nil(next_cursor)
        })
      else
        {:error, reason} -> agent_vmm_query_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/admin/compute/agent-vmm/nodes/:registration_id" do
    with_admin_query(conn, fn ->
      tenant_id = conn.query_params["tenant_id"] || ""

      case SalixStore.AgentVMMAdminProjection.get_node(tenant_id, registration_id) do
        {:ok, node} -> send_json(conn, 200, node)
        {:error, reason} -> agent_vmm_query_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/admin/compute/agent-vmm/commands/:action/:target_id" do
    attrs = conn.body_params || %{}
    tenant_id = if is_binary(attrs["tenant_id"]), do: attrs["tenant_id"], else: "invalid"

    result =
      run_agent_vmm_admin_command(conn, action, tenant_id, target_id, attrs)

    case result do
      {:ok, response} -> send_json(conn, 202, response)
      {:error, reason} -> admin_command_error(conn, reason)
    end
  end

  post "/v1/comma/admin/users" do
    attrs = conn.body_params || %{}
    email = attrs["email"] |> to_string() |> String.trim() |> String.downcase()

    result =
      run_admin_command(
        conn,
        "create_user",
        "user",
        email,
        "create-user:#{email}",
        fn actor, command_attrs ->
          Comma.Admin.create_user_with_access(
            command_attrs,
            command_attrs["admin_access"],
            actor,
            admin_reason(actor, command_attrs)
          )
        end
      )

    case result do
      {:ok, user} -> send_json(conn, 201, user)
      {:error, reason} -> admin_command_error(conn, reason)
    end
  end

  get "/v1/comma/admin/audit-events" do
    with_admin_query(conn, fn ->
      case Comma.Admin.list_audit_events(
             limit: parse_int(conn.query_params["limit"], 50),
             cursor: conn.query_params["cursor"],
             action: conn.query_params["action"],
             actor_email: conn.query_params["actor_email"],
             target_type: conn.query_params["target_type"],
             target_id: conn.query_params["target_id"],
             cursor_secret: conn.assigns[:auth_token]
           ) do
        {:ok, page} ->
          conn
          |> put_resp_header("cache-control", "no-store")
          |> send_json(200, page)

        {:error, :invalid_cursor} ->
          send_error(conn, 400, :invalid_cursor)

        {:error, :invalid_filter} ->
          send_error(conn, 400, :invalid_filter)

        {:error, reason} ->
          send_error(conn, 500, reason)
      end
    end)
  end

  # The accounts a search names (Comma.Admin.lookup/1): bounded exact and prefix reads.
  get "/v1/comma/admin/lookup" do
    with_admin_query(conn, fn ->
      case Comma.Admin.lookup(conn.query_params["q"]) do
        {:ok, result} ->
          conn
          |> put_resp_header("cache-control", "no-store")
          |> send_json(200, result)

        {:error, :invalid_filter} ->
          send_error(conn, 400, :invalid_filter)
      end
    end)
  end

  get "/v1/comma/admin/stats/users" do
    with_admin_query(conn, fn ->
      {:ok, stats} = Comma.Admin.user_stats()

      conn
      |> put_resp_header("cache-control", "no-store")
      |> send_json(200, stats)
    end)
  end

  get "/v1/comma/admin/users" do
    with_admin_query(conn, fn ->
      case Comma.Admin.list_users(
             limit: parse_int(conn.query_params["limit"], 100),
             cursor: conn.query_params["cursor"],
             email: conn.query_params["email"],
             query: conn.query_params["query"],
             cursor_secret: conn.assigns[:auth_token]
           ) do
        {:ok, page} -> send_json(conn, 200, page)
        {:error, :invalid_cursor} -> send_error(conn, 400, :invalid_cursor)
        {:error, :invalid_filter} -> send_error(conn, 400, :invalid_filter)
        {:error, reason} -> send_error(conn, 500, reason)
      end
    end)
  end

  get "/v1/comma/admin/users/:id" do
    with_admin_query(conn, fn ->
      case Comma.Admin.get_user(id) do
        {:ok, user} -> send_json(conn, 200, user)
        {:error, :not_found} -> send_error(conn, 404, :not_found)
        {:error, reason} -> send_error(conn, 500, reason)
      end
    end)
  end

  get "/v1/comma/admin/users/:id/sessions" do
    with_admin_query(conn, fn ->
      case Comma.Admin.list_user_sessions(id,
             limit: parse_int(conn.query_params["limit"], 50),
             cursor: conn.query_params["cursor"],
             status: conn.query_params["status"],
             client_kind: conn.query_params["client_kind"],
             sort: conn.query_params["sort"]
           ) do
        {:ok, page} ->
          conn
          |> put_resp_header("cache-control", "no-store")
          |> send_json(200, page)

        {:error, :invalid_cursor} ->
          send_error(conn, 400, :invalid_cursor)

        {:error, :invalid_filter} ->
          send_error(conn, 400, :invalid_filter)

        {:error, :not_found} ->
          send_error(conn, 404, :not_found)

        {:error, reason} ->
          send_error(conn, 500, reason)
      end
    end)
  end

  get "/v1/comma/admin/users/:id/workspaces" do
    with_admin_query(conn, fn ->
      case Comma.Admin.get_user_workspace_billing(id) do
        {:ok, overview} ->
          conn
          |> put_resp_header("cache-control", "no-store")
          |> send_json(200, overview)

        {:error, :not_found} ->
          send_error(conn, 404, :not_found)

        {:error, :workspace_invariant} ->
          send_error(conn, 409, :workspace_invariant)

        {:error, :billing_unavailable} ->
          send_error(conn, 503, :billing_unavailable)

        {:error, reason} ->
          send_error(conn, 500, reason)
      end
    end)
  end

  get "/v1/comma/admin/users/:id/workspaces/agent-models" do
    with_admin_query(conn, fn ->
      case Comma.Admin.get_user_workspace_agent_models(id) do
        {:ok, projection} ->
          conn
          |> put_resp_header("cache-control", "no-store")
          |> send_json(200, projection)

        {:error, reason} ->
          workspace_agent_models_error(conn, reason)
      end
    end)
  end

  # The Workspace's own Signal number, overriding the platform number
  # (docs/messaging-voice.md). Salix owns the setting; Comma audits the change.
  get "/v1/comma/admin/users/:id/workspaces/signal-number" do
    with_admin_query(conn, fn ->
      with {:ok, workspace} <- Comma.Admin.user_workspace_tenant(id),
           {:ok, view} <- Salix.Control.Signal.tenant_number(workspace["salix_tenant_id"]) do
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(
          200,
          view |> public_signal() |> Map.put("workspace_id", workspace["workspace_id"])
        )
      else
        {:error, reason} -> signal_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/admin/users/:id/workspaces/signal-number" do
    number = signal_number_param(conn.body_params)

    result =
      run_admin_command(
        conn,
        "update_workspace_signal_number",
        "user_workspace",
        id,
        "workspace-signal-number:#{id}:#{number}",
        fn _actor, _attrs ->
          with {:ok, workspace} <- Comma.Admin.user_workspace_tenant(id) do
            Salix.Control.Signal.put_tenant_number(workspace["salix_tenant_id"], %{
              "number" => number
            })
          end
        end
      )

    case result do
      {:ok, view} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(200, public_signal(view))

      {:error, reason} ->
        signal_error(conn, reason)
    end
  end

  # The Workspace's own coding sandbox limit, overriding the deployment default
  # (docs/compute-devices.md#coding-sandboxes). Salix owns the setting; Comma
  # audits the change. `max_sandboxes: null` clears the override.
  get "/v1/comma/admin/users/:id/workspaces/sandbox-limit" do
    with_admin_query(conn, fn ->
      with {:ok, workspace} <- Comma.Admin.user_workspace_tenant(id),
           {:ok, view} <- SalixWeb.L4ES.sandbox_limit(workspace["salix_tenant_id"]) do
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(200, Map.put(view, "workspace_id", workspace["workspace_id"]))
      else
        {:error, reason} -> sandbox_limit_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/admin/users/:id/workspaces/sandbox-limit" do
    max = Map.get(conn.body_params, "max_sandboxes", :missing)

    result =
      run_admin_command(
        conn,
        "update_workspace_sandbox_limit",
        "user_workspace",
        id,
        "workspace-sandbox-limit:#{id}:#{if is_integer(max), do: max, else: "default"}",
        fn _actor, _attrs ->
          with {:ok, workspace} <- Comma.Admin.user_workspace_tenant(id) do
            SalixWeb.L4ES.put_sandbox_limit(workspace["salix_tenant_id"], max)
          end
        end
      )

    case result do
      {:ok, view} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(200, view)

      {:error, reason} ->
        sandbox_limit_error(conn, reason)
    end
  end

  get "/v1/comma/admin/users/:id/workspaces/always-on" do
    with_admin_query(conn, fn ->
      case CommaWeb.AdminWorkspaceSandboxCommands.always_on(conn, id) do
        {:ok, view} ->
          conn
          |> put_resp_header("cache-control", "no-store")
          |> send_json(200, view)

        {:error, reason} ->
          admin_workspace_sandbox_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/admin/users/:id/workspaces/always-on-limit" do
    result =
      observe_admin_command(
        CommaWeb.AdminWorkspaceSandboxCommands.set_always_on_action(),
        fn ->
          CommaWeb.AdminWorkspaceSandboxCommands.set_always_on_limit(conn, id)
        end
      )

    case result do
      {:ok, applied} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(200, applied)

      {:error, reason} ->
        admin_workspace_sandbox_error(conn, reason)
    end
  end

  post "/v1/comma/admin/users/:id/workspaces/always-on/:workload_id/release" do
    result =
      observe_admin_command(
        CommaWeb.AdminWorkspaceSandboxCommands.release_always_on_action(),
        fn ->
          CommaWeb.AdminWorkspaceSandboxCommands.release_always_on(conn, id, workload_id)
        end
      )

    case result do
      {:ok, applied} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(200, applied)

      {:error, reason} ->
        admin_workspace_sandbox_error(conn, reason)
    end
  end

  patch "/v1/comma/admin/users/:id" do
    result =
      run_admin_command(
        conn,
        "update_user",
        "user",
        id,
        "update-user:#{id}",
        fn _actor, attrs -> Comma.Admin.update_user(id, attrs) end
      )

    case result do
      {:ok, user} -> send_json(conn, 200, user)
      {:error, reason} -> admin_command_error(conn, reason)
    end
  end

  # Support changes the login email of a person who cannot read the old
  # mailbox any more, after checking who they are.
  put "/v1/comma/admin/users/:id/email" do
    result =
      run_admin_command(
        conn,
        "change_user_email",
        "user",
        id,
        "change-email:#{id}",
        fn _actor, attrs -> Comma.Admin.change_user_email(id, attrs["email"]) end
      )

    case result do
      {:ok, user} -> send_json(conn, 200, user)
      {:error, reason} -> admin_command_error(conn, reason)
    end
  end

  get "/v1/comma/admin/users/:id/deletion" do
    with_admin_query(conn, fn ->
      case Comma.Admin.get_user_deletion(id) do
        {:ok, status} ->
          conn
          |> put_resp_header("cache-control", "no-store")
          |> send_json(200, status)

        {:error, :not_found} ->
          send_error(conn, 404, :not_found)

        {:error, reason} ->
          send_error(conn, 500, reason)
      end
    end)
  end

  # Audited operator immediate account deletion (e.g. verified GDPR Art. 17
  # erasure request): bypasses the 7-day grace window and email code while
  # enforcing sole-owner and renewing-subscription guards.
  post "/v1/comma/admin/users/:id/delete" do
    result =
      run_admin_command(
        conn,
        "delete_user",
        "user",
        id,
        "delete-user:#{id}",
        fn actor, _attrs -> Comma.Admin.delete_user(actor, id) end
      )

    case result do
      {:ok, {body, effects}} ->
        Comma.AccountDeletion.run_post_commit(id, effects)
        send_json(conn, 200, body)

      {:error, {:sole_owner_must_transfer, orgs}} ->
        send_json(conn, 409, %{
          "error" => "sole_owner_must_transfer",
          "orgs" =>
            Enum.map(orgs, fn org ->
              %{"id" => org.org_id, "name" => org.org_name, "slug" => org.org_slug}
            end)
        })

      {:error, reason} when reason in [:subscription_active, :cannot_delete_self] ->
        send_error(conn, 409, reason)

      {:error, :bft_subsystem_unavailable} ->
        send_error(conn, 503, :bft_subsystem_unavailable)

      {:error, reason} ->
        admin_command_error(conn, reason)
    end
  end

  put "/v1/comma/admin/users/:id/admin-access" do
    attrs = conn.body_params || %{}
    decision = attrs["decision"]

    result =
      run_admin_command(
        conn,
        "set_admin_access",
        "user",
        id,
        "admin-access:#{id}:#{decision}",
        fn actor, command_attrs ->
          Comma.Admin.set_admin_access(
            id,
            command_attrs["decision"],
            actor,
            admin_reason(actor, command_attrs)
          )
        end
      )

    case result do
      {:ok, user} -> send_json(conn, 200, user)
      {:error, reason} -> admin_command_error(conn, reason)
    end
  end

  post "/v1/comma/admin/users/:id/sessions" do
    with_ops_admin(conn, fn ->
      case Comma.Admin.create_session(id, conn.body_params || %{}) do
        {:ok, session} ->
          send_json(conn, 201, session)

        {:error, :not_found} ->
          send_error(conn, 404, :not_found)

        {:error, reason} ->
          send_error(conn, 400, reason)
      end
    end)
  end

  post "/v1/comma/admin/users/:id/support-sessions" do
    result =
      run_admin_command(
        conn,
        "create_support_session",
        "user",
        id,
        "support-session:#{id}",
        fn _actor, attrs -> Comma.Admin.create_support_session(id, attrs) end
      )

    case result do
      {:ok, session} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(201, session)

      {:error, reason} ->
        admin_command_error(conn, reason)
    end
  end

  post "/v1/comma/admin/users/:id/sessions/revoke-all" do
    result =
      run_admin_command(
        conn,
        "revoke_all_user_sessions",
        "user",
        id,
        "revoke-all-sessions:#{id}",
        fn _actor, _attrs -> Comma.Admin.revoke_all_user_sessions(id) end
      )

    case result do
      {:ok, response} -> send_json(conn, 200, response)
      {:error, reason} -> admin_command_error(conn, reason)
    end
  end

  post "/v1/comma/admin/users/:id/sessions/:session_id/revoke" do
    result =
      run_admin_command(
        conn,
        "revoke_user_session",
        "session",
        session_id,
        "revoke-session:#{session_id}",
        fn _actor, _attrs -> Comma.Admin.revoke_user_session(id, session_id) end
      )

    case result do
      {:ok, response} -> send_json(conn, 200, response)
      {:error, reason} -> admin_command_error(conn, reason)
    end
  end

  post "/v1/comma/admin/users/:id/workspaces" do
    result =
      run_admin_command(
        conn,
        "bootstrap_workspace",
        "user",
        id,
        "default-workspace:#{id}",
        fn _actor, _attrs -> Comma.Admin.ensure_default_workspace(id) end
      )

    case result do
      {:ok, workspace} -> send_json(conn, 200, workspace)
      {:error, reason} -> admin_command_error(conn, reason)
    end
  end

  put "/v1/comma/admin/users/:id/workspaces/agent-models/:role" do
    attrs = conn.body_params || %{}

    # The expected command names the model the request chooses; "default"
    # follows the platform model of the role.
    model_key =
      case attrs["model"] do
        nil -> "default"
        %{"kind" => kind} = model -> "#{kind}:#{model["model"] || model["tier"]}"
        _invalid -> "invalid"
      end

    result =
      run_admin_command(
        conn,
        "update_workspace_agent_model",
        "user_workspace",
        id,
        "workspace-agent-model:#{id}:#{role}:#{model_key}",
        fn _actor, command_attrs ->
          Comma.Admin.update_user_workspace_agent_model(
            id,
            role,
            command_attrs["model"]
          )
        end
      )

    case result do
      {:ok, agent_model} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(200, agent_model)

      {:error, reason} ->
        admin_command_error(conn, reason)
    end
  end

  post "/v1/comma/admin/users/:id/workspace-credits" do
    result = run_workspace_credit_command(conn, id)

    case result do
      {:ok, manual_grant} ->
        send_json(conn, 201, public_manual_grant_result(manual_grant))

      {:error, reason} ->
        admin_command_error(conn, reason)
    end
  end

  # Comma for Teams Organizations for platform operations (Comma.Admin.Organizations):
  # read-only identity, counts, Team Workspace flag, billing, and pool. CFT
  # unreachable answers 503.
  get "/v1/comma/admin/organizations" do
    with_admin_query(conn, fn ->
      case Comma.Admin.Organizations.list(
             q: conn.query_params["q"],
             cursor: conn.query_params["cursor"],
             limit: parse_int(conn.query_params["limit"], 25)
           ) do
        {:ok, page} ->
          conn
          |> put_resp_header("cache-control", "no-store")
          |> send_json(200, page)

        {:error, reason} ->
          admin_organization_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/admin/organizations/:org_id" do
    with_admin_query(conn, fn ->
      case Comma.Admin.Organizations.get(org_id) do
        {:ok, detail} ->
          conn
          |> put_resp_header("cache-control", "no-store")
          |> send_json(200, detail)

        {:error, reason} ->
          admin_organization_error(conn, reason)
      end
    end)
  end

  # Monthly Team Workspace pool grants (CommaWeb.AdminOrganizationCommands):
  # a human Comma admin only, receipted and audited on the Organization.
  post "/v1/comma/admin/organizations/:org_id/pool-grants" do
    result =
      observe_admin_command(Comma.Admin.Organizations.grant_action(), fn ->
        CommaWeb.AdminOrganizationCommands.grant(conn, org_id)
      end)

    case result do
      {:ok, grant} -> send_json(conn, 201, grant)
      {:error, reason} -> admin_organization_error(conn, reason)
    end
  end

  post "/v1/comma/admin/organizations/:org_id/pool-grants/:command_id/void" do
    result =
      observe_admin_command(Comma.Admin.Organizations.void_action(), fn ->
        CommaWeb.AdminOrganizationCommands.void(conn, org_id, command_id)
      end)

    case result do
      {:ok, voided} -> send_json(conn, 200, voided)
      {:error, reason} -> admin_organization_error(conn, reason)
    end
  end

  # The Organization's always-on seats and live sandbox limit
  # (CommaWeb.AdminOrganizationCommands): a human Comma admin only; each
  # write is receipted and audited on the Organization.
  get "/v1/comma/admin/organizations/:org_id/sandboxes" do
    case CommaWeb.AdminOrganizationCommands.sandboxes(conn, org_id) do
      {:ok, view} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(200, view)

      {:error, reason} ->
        admin_organization_error(conn, reason)
    end
  end

  put "/v1/comma/admin/organizations/:org_id/sandboxes/always-on-limit" do
    result =
      observe_admin_command(CommaWeb.AdminOrganizationCommands.set_always_on_action(), fn ->
        CommaWeb.AdminOrganizationCommands.set_always_on_limit(conn, org_id)
      end)

    case result do
      {:ok, applied} -> send_json(conn, 200, applied)
      {:error, reason} -> admin_organization_error(conn, reason)
    end
  end

  put "/v1/comma/admin/organizations/:org_id/sandboxes/max-sandboxes" do
    result =
      observe_admin_command(CommaWeb.AdminOrganizationCommands.set_max_sandboxes_action(), fn ->
        CommaWeb.AdminOrganizationCommands.set_max_sandboxes(conn, org_id)
      end)

    case result do
      {:ok, applied} -> send_json(conn, 200, applied)
      {:error, reason} -> admin_organization_error(conn, reason)
    end
  end

  post "/v1/comma/admin/organizations/:org_id/sandboxes/always-on/:workload_id/release" do
    result =
      observe_admin_command(CommaWeb.AdminOrganizationCommands.release_always_on_action(), fn ->
        CommaWeb.AdminOrganizationCommands.release_always_on(conn, org_id, workload_id)
      end)

    case result do
      {:ok, released} -> send_json(conn, 200, released)
      {:error, reason} -> admin_organization_error(conn, reason)
    end
  end

  # OAuth IdP client lifecycle (docs/identity-security.md, PR 8/10).
  # Named admin commands with reason/confirmation/idempotency + durable
  # audit via run_admin_command; the client secret appears exactly once,
  # in the create/rotate response, never in queries or audit rows.
  get "/v1/comma/admin/oauth-clients" do
    with_admin_query(conn, fn ->
      if CommaWeb.OauthIdpEndpoints.enabled?() do
        send_json(conn, 200, %{"data" => Comma.OauthIdp.ClientAdmin.list()})
      else
        send_error(conn, 404, :not_found)
      end
    end)
  end

  post "/v1/comma/admin/oauth-clients" do
    # The rejected-audit target for invalid input; validation itself
    # never calls to_string on untrusted terms (a structured name is a
    # typed 400, not a 500).
    rejected_target =
      case conn.body_params do
        %{"name" => name} when is_binary(name) -> String.slice(String.trim(name), 0, 64)
        _other -> "invalid"
      end

    result =
      run_oauth_client_command(conn, "create_oauth_client", rejected_target, fn attrs ->
        with {:ok, command} <- Comma.OauthIdp.ClientAdmin.parse_create(attrs) do
          {:ok,
           %{
             command: {:create, command},
             target_type: "oauth_client",
             target_id: command.name,
             expected_confirmation: "create-oauth-client:#{command.name}",
             fingerprint:
               Map.take(attrs, ["name", "redirect_uris", "confidential", "first_party"])
           }}
        end
      end)

    case result do
      {:ok, client} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(201, client)

      {:error, reason} ->
        admin_command_error(conn, reason)
    end
  end

  post "/v1/comma/admin/oauth-clients/:id/rotate-secret" do
    result =
      run_oauth_client_command(conn, "rotate_oauth_client_secret", id, fn attrs ->
        with {:ok, client_id} <- Comma.OauthIdp.ClientAdmin.parse_rotate(id, attrs) do
          {:ok, oauth_lifecycle_prepared(:rotate, "rotate-oauth-client-secret", client_id)}
        end
      end)

    case result do
      {:ok, client} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(200, client)

      {:error, reason} ->
        admin_command_error(conn, reason)
    end
  end

  post "/v1/comma/admin/oauth-clients/:id/disable" do
    result =
      run_oauth_client_command(conn, "disable_oauth_client", id, fn attrs ->
        with {:ok, client_id} <- Comma.OauthIdp.ClientAdmin.parse_lifecycle(id, attrs) do
          {:ok, oauth_lifecycle_prepared(:disable, "disable-oauth-client", client_id)}
        end
      end)

    case result do
      {:ok, client} -> send_json(conn, 200, client)
      {:error, reason} -> admin_command_error(conn, reason)
    end
  end

  post "/v1/comma/admin/oauth-clients/:id/enable" do
    result =
      run_oauth_client_command(conn, "enable_oauth_client", id, fn attrs ->
        with {:ok, client_id} <- Comma.OauthIdp.ClientAdmin.parse_lifecycle(id, attrs) do
          {:ok, oauth_lifecycle_prepared(:enable, "enable-oauth-client", client_id)}
        end
      end)

    case result do
      {:ok, client} -> send_json(conn, 200, client)
      {:error, reason} -> admin_command_error(conn, reason)
    end
  end

  # Platform takedown of a Mini App: it stops at once and its backend scripts are deleted.
  post "/v1/comma/admin/mini-apps/:id/disable" do
    conn
    |> run_admin_command(
      "disable_mini_app",
      "mini_app",
      id,
      "disable-mini-app:" <> id,
      fn _actor, _attrs -> CommaWeb.MiniAppEndpoints.admin_command(:disable, id) end
    )
    |> send_mini_app_admin_result(conn)
  end

  post "/v1/comma/admin/mini-apps/:id/enable" do
    conn
    |> run_admin_command(
      "enable_mini_app",
      "mini_app",
      id,
      "enable-mini-app:" <> id,
      fn _actor, _attrs -> CommaWeb.MiniAppEndpoints.admin_command(:enable, id) end
    )
    |> send_mini_app_admin_result(conn)
  end

  # ── CMFT (Comma Machine for Teams on CFT Projects / Swarms) ────────────

  get "/v1/comma/admin/cmft/projects" do
    with_admin_query(conn, fn ->
      opts =
        []
        |> then(fn acc ->
          case conn.query_params["org_id"] do
            org_id when is_binary(org_id) and org_id != "" -> Keyword.put(acc, :org_id, org_id)
            _ -> acc
          end
        end)
        |> maybe_put_cmft_page_opt(:limit, conn.query_params["limit"])
        |> maybe_put_cmft_page_opt(:offset, conn.query_params["offset"])

      case Comma.Ports.CmftControl.list_projects(opts) do
        %{"projects" => _} = page ->
          send_json(conn, 200, page)

        projects when is_list(projects) ->
          send_json(conn, 200, %{"projects" => projects})

        {:error, reason} ->
          send_cmft_result({:error, reason}, conn)
      end
    end)
  end

  get "/v1/comma/admin/cmft/projects/:project_id" do
    with_admin_query(conn, fn ->
      project_id
      |> Comma.Ports.CmftControl.get_project_status()
      |> send_cmft_result(conn)
    end)
  end

  put "/v1/comma/admin/cmft/projects/:project_id/mode" do
    conn
    |> run_admin_command(
      "cmft_set_project_mode",
      "cft_project",
      project_id,
      "cmft-set-project-mode:" <> project_id,
      fn _actor, attrs ->
        mode = attrs["execution_mode"]
        opts = [force: attrs["force"] == true, cmft_config: attrs["cmft_config"]]
        Comma.Ports.CmftControl.set_execution_mode(project_id, mode, opts)
      end
    )
    |> send_cmft_result(conn)
  end

  get "/v1/comma/admin/cmft/projects/:project_id/workspaces" do
    with_admin_query(conn, fn ->
      project_id
      |> CommaWeb.CmftWorkspaces.list()
      |> send_cmft_result(conn)
    end)
  end

  post "/v1/comma/admin/cmft/projects/:project_id/workspaces/connect_line" do
    conn
    |> run_admin_command(
      "cmft_create_workspace_connect_line",
      "cft_project",
      project_id,
      "cmft-create-workspace-connect-line:" <> project_id,
      fn _actor, _attrs -> CommaWeb.CmftWorkspaces.connect_line(project_id) end
    )
    |> send_cmft_result(conn, 201)
  end

  put "/v1/comma/admin/cmft/projects/:project_id/workspace" do
    conn
    |> run_admin_command(
      "cmft_bind_workspace",
      "cft_project",
      project_id,
      "cmft-bind-workspace:" <> project_id,
      fn _actor, attrs -> CommaWeb.CmftWorkspaces.bind(project_id, attrs) end
    )
    |> send_cmft_result(conn)
  end

  put "/v1/comma/admin/cmft/projects/:project_id/workspace/mode" do
    conn
    |> run_admin_command(
      "cmft_set_workspace_mode",
      "cft_project",
      project_id,
      "cmft-set-workspace-mode:" <> project_id,
      fn _actor, attrs -> CommaWeb.CmftWorkspaces.set_mode(project_id, attrs) end
    )
    |> send_cmft_result(conn)
  end

  delete "/v1/comma/admin/cmft/projects/:project_id/workspace" do
    conn
    |> run_admin_command(
      "cmft_unbind_workspace",
      "cft_project",
      project_id,
      "cmft-unbind-workspace:" <> project_id,
      fn _actor, _attrs -> CommaWeb.CmftWorkspaces.unbind(project_id) end
    )
    |> send_cmft_result(conn)
  end

  post "/v1/comma/admin/cmft/projects/:project_id/sandboxes" do
    conn
    |> run_admin_command(
      "cmft_create_sandbox",
      "cft_project",
      project_id,
      "cmft-create-sandbox:" <> project_id,
      fn actor, attrs ->
        enroller_user_id =
          case actor do
            %{"id" => uid} when is_binary(uid) -> uid
            _ -> "cmft-ops"
          end

        origin = CommaWeb.StationOrigin.of(conn)

        create_attrs =
          attrs
          |> Map.put_new("enroller_user_id", enroller_user_id)
          |> then(fn m ->
            if is_binary(origin), do: Map.put_new(m, "cloud_origin", origin), else: m
          end)

        Comma.Ports.CmftControl.create_sandbox(project_id, create_attrs)
      end
    )
    |> send_cmft_result(conn, 201)
  end

  post "/v1/comma/admin/cmft/sandboxes/:sandbox_id/start" do
    conn
    |> run_admin_command(
      "cmft_start_sandbox",
      "cmft_sandbox",
      sandbox_id,
      "cmft-start-sandbox:" <> sandbox_id,
      fn _actor, _attrs -> Comma.Ports.CmftControl.start_sandbox(sandbox_id) end
    )
    |> send_cmft_result(conn)
  end

  post "/v1/comma/admin/cmft/sandboxes/:sandbox_id/stop" do
    conn
    |> run_admin_command(
      "cmft_stop_sandbox",
      "cmft_sandbox",
      sandbox_id,
      "cmft-stop-sandbox:" <> sandbox_id,
      fn _actor, _attrs -> Comma.Ports.CmftControl.stop_sandbox(sandbox_id) end
    )
    |> send_cmft_result(conn)
  end

  post "/v1/comma/admin/cmft/sandboxes/:sandbox_id/restart" do
    conn
    |> run_admin_command(
      "cmft_restart_sandbox",
      "cmft_sandbox",
      sandbox_id,
      "cmft-restart-sandbox:" <> sandbox_id,
      fn _actor, _attrs -> Comma.Ports.CmftControl.restart_sandbox(sandbox_id) end
    )
    |> send_cmft_result(conn)
  end

  post "/v1/comma/admin/cmft/sandboxes/:sandbox_id/sync" do
    conn
    |> run_admin_command(
      "cmft_sync_sandbox",
      "cmft_sandbox",
      sandbox_id,
      "cmft-sync-sandbox:" <> sandbox_id,
      fn _actor, _attrs -> Comma.Ports.CmftControl.sync_sandbox(sandbox_id) end
    )
    |> send_cmft_result(conn)
  end

  delete "/v1/comma/admin/cmft/sandboxes/:sandbox_id" do
    conn
    |> run_admin_command(
      "cmft_delete_sandbox",
      "cmft_sandbox",
      sandbox_id,
      "cmft-delete-sandbox:" <> sandbox_id,
      fn _actor, _attrs -> Comma.Ports.CmftControl.delete_sandbox(sandbox_id) end
    )
    |> send_cmft_result(conn)
  end

  get "/v1/comma/admin/cmft/pools" do
    with_admin_query(conn, fn ->
      opts =
        []
        |> maybe_put_cmft_page_opt(:limit, conn.query_params["limit"])
        |> maybe_put_cmft_page_opt(:offset, conn.query_params["offset"])

      case Comma.Ports.CmftControl.list_pools(opts) do
        %{"pools" => _} = page ->
          send_json(conn, 200, page)

        pools when is_list(pools) ->
          send_json(conn, 200, %{"pools" => pools})

        {:error, reason} ->
          send_cmft_result({:error, reason}, conn)
      end
    end)
  end

  post "/v1/comma/admin/cmft/pools" do
    conn
    |> run_admin_command(
      "cmft_create_subscription_pool",
      "cmft_subscription_pool",
      "new",
      "cmft-create-pool",
      fn _actor, attrs -> Comma.Ports.CmftControl.create_pool(attrs) end
    )
    |> send_cmft_result(conn, 201)
  end

  patch "/v1/comma/admin/cmft/pools/:pool_id" do
    conn
    |> run_admin_command(
      "cmft_update_subscription_pool",
      "cmft_subscription_pool",
      pool_id,
      "cmft-update-pool:" <> pool_id,
      fn _actor, attrs -> Comma.Ports.CmftControl.update_pool(pool_id, attrs) end
    )
    |> send_cmft_result(conn)
  end

  delete "/v1/comma/admin/cmft/pools/:pool_id" do
    conn
    |> run_admin_command(
      "cmft_delete_subscription_pool",
      "cmft_subscription_pool",
      pool_id,
      "cmft-delete-pool:" <> pool_id,
      fn _actor, _attrs -> Comma.Ports.CmftControl.delete_pool(pool_id) end
    )
    |> send_cmft_result(conn)
  end

  post "/v1/comma/admin/cmft/pools/:pool_id/accounts" do
    conn
    |> run_admin_command(
      "cmft_add_subscription_account",
      "cmft_subscription_pool",
      pool_id,
      "cmft-add-account:" <> pool_id,
      fn _actor, attrs -> Comma.Ports.CmftControl.add_account(pool_id, attrs) end
    )
    |> send_cmft_result(conn, 201)
  end

  patch "/v1/comma/admin/cmft/accounts/:account_id" do
    conn
    |> run_admin_command(
      "cmft_update_subscription_account",
      "cmft_subscription_account",
      account_id,
      "cmft-update-account:" <> account_id,
      fn _actor, attrs -> Comma.Ports.CmftControl.update_account(account_id, attrs) end
    )
    |> send_cmft_result(conn)
  end

  delete "/v1/comma/admin/cmft/accounts/:account_id" do
    conn
    |> run_admin_command(
      "cmft_delete_subscription_account",
      "cmft_subscription_account",
      account_id,
      "cmft-delete-account:" <> account_id,
      fn _actor, _attrs -> Comma.Ports.CmftControl.delete_account(account_id) end
    )
    |> send_cmft_result(conn)
  end

  put "/v1/comma/admin/cmft/accounts/:account_id/assign" do
    conn
    |> run_admin_command(
      "cmft_assign_subscription_account",
      "cmft_subscription_account",
      account_id,
      "cmft-assign-account:" <> account_id,
      fn _actor, attrs ->
        Comma.Ports.CmftControl.assign_account(account_id, attrs["sandbox_id"])
      end
    )
    |> send_cmft_result(conn)
  end

  post "/v1/comma/admin/cmft/accounts/:account_id/refresh" do
    conn
    |> run_admin_command(
      "cmft_refresh_subscription_account",
      "cmft_subscription_account",
      account_id,
      "cmft-refresh-account:" <> account_id,
      fn _actor, _attrs -> Comma.Ports.CmftControl.refresh_account(account_id) end
    )
    |> send_cmft_result(conn)
  end

  get "/v1/comma/admin/desktop-flags" do
    with_admin_query(conn, fn ->
      case Comma.DesktopFeatureFlags.get_policy() do
        {:ok, policy} -> send_json(conn, 200, policy)
        {:error, reason} -> send_error(conn, 503, reason)
      end
    end)
  end

  put "/v1/comma/admin/desktop-flags" do
    result =
      run_admin_command(
        conn,
        "update_desktop_flags",
        "desktop_flags",
        "comma",
        "update-desktop-flags:comma",
        fn actor, attrs ->
          keys = ~w(expected_revision overrides reason idempotency_key confirmation)

          cond do
            Map.keys(conn.body_params) -- keys != [] ->
              {:error, :invalid_desktop_flags}

            actor == :ops ->
              Comma.Admin.run_desktop_flags_ops(attrs, fn id ->
                Comma.DesktopFeatureFlags.update_policy(Map.put(attrs, "admin_command_id", id))
              end)

            true ->
              Comma.DesktopFeatureFlags.update_policy(attrs)
          end
        end
      )

    case result do
      {:ok, policy} ->
        Comma.DesktopFeatureFlags.publish(policy)
        send_json(conn, 200, policy)

      {:error, :desktop_flags_unavailable} ->
        send_error(conn, 503, :desktop_flags_unavailable)

      {:error, reason} ->
        admin_command_error(conn, reason)
    end
  end

  get "/v1/comma/admin/guest-mode" do
    with_admin_query(conn, fn ->
      case Comma.GuestMode.get_policy() do
        {:ok, policy} -> send_json(conn, 200, policy)
        {:error, reason} -> send_error(conn, 503, reason)
      end
    end)
  end

  put "/v1/comma/admin/guest-mode" do
    conn
    |> run_admin_command(
      "update_guest_policy",
      "guest_policy",
      "comma",
      "update-guest-policy:comma",
      fn _actor, attrs -> Comma.GuestMode.update_policy(attrs) end
    )
    |> send_guest_policy_result(conn)
  end

  post "/v1/comma/admin/guest-mode/tenant" do
    conn
    |> run_admin_command(
      "create_guest_tenant",
      "guest_policy",
      "comma",
      "create-guest-tenant:comma",
      fn _actor, attrs -> Comma.GuestMode.create_tenant(attrs) end
    )
    |> send_guest_policy_result(conn)
  end

  get "/v1/comma/admin/billing/free-router-models" do
    with_admin_query(conn, fn ->
      case Comma.Billing.RouterModels.get() do
        {:ok, policy} -> send_json(conn, 200, policy)
        {:error, reason} -> send_error(conn, 503, reason)
      end
    end)
  end

  put "/v1/comma/admin/billing/free-router-models" do
    result =
      run_admin_command(
        conn,
        "update_free_router_models",
        "billing_policy",
        "comma",
        "update-free-router-models:comma",
        fn _actor, attrs -> Comma.Billing.RouterModels.update(attrs) end
      )

    case result do
      {:ok, policy} -> send_json(conn, 200, policy)
      {:error, :billing_policy_conflict} -> send_error(conn, 409, :billing_policy_conflict)
      {:error, reason} -> admin_command_error(conn, reason)
    end
  end

  # Hosted model policies (CommaWeb.AdminHostedModelEndpoints): any admin
  # reads; a human Comma admin writes, receipted and audited.
  get "/v1/comma/admin/billing/hosted-models" do
    with_admin_query(conn, fn ->
      case CommaWeb.AdminHostedModelEndpoints.list() do
        {:ok, body} ->
          conn |> put_resp_header("cache-control", "no-store") |> send_json(200, body)

        {:error, reason} ->
          hosted_model_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/admin/billing/hosted-models/preview" do
    with_admin_query(conn, fn ->
      case CommaWeb.AdminHostedModelEndpoints.preview(conn.body_params || %{}) do
        {:ok, body} -> send_json(conn, 200, body)
        {:error, reason} -> hosted_model_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/admin/billing/hosted-models" do
    result =
      observe_admin_command("update_model_selection_policy", fn ->
        CommaWeb.AdminHostedModelEndpoints.put_plan(conn)
      end)

    case result do
      {:ok, row} -> send_json(conn, 200, row)
      {:error, reason} -> hosted_model_error(conn, reason)
    end
  end

  get "/v1/comma/admin/organizations/:org_id/hosted-models" do
    with_admin_query(conn, fn ->
      case CommaWeb.AdminHostedModelEndpoints.get_org(org_id) do
        {:ok, body} ->
          conn |> put_resp_header("cache-control", "no-store") |> send_json(200, body)

        {:error, reason} ->
          hosted_model_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/admin/organizations/:org_id/hosted-models" do
    result =
      observe_admin_command("update_model_selection_policy", fn ->
        CommaWeb.AdminHostedModelEndpoints.put_org(conn, org_id)
      end)

    case result do
      {:ok, row} -> send_json(conn, 200, row)
      {:error, reason} -> hosted_model_error(conn, reason)
    end
  end

  delete "/v1/comma/admin/organizations/:org_id/hosted-models" do
    result =
      observe_admin_command("update_model_selection_policy", fn ->
        CommaWeb.AdminHostedModelEndpoints.delete_org(conn, org_id)
      end)

    case result do
      {:ok, row} -> send_json(conn, 200, row)
      {:error, reason} -> hosted_model_error(conn, reason)
    end
  end

  get "/v1/comma/admin/billing/package-multipliers" do
    with_admin_query(conn, fn ->
      admin_models_result(conn, CommaWeb.AdminPackageMultipliers.list())
    end)
  end

  put "/v1/comma/admin/billing/package-multipliers" do
    admin_models_result(conn, CommaWeb.AdminPackageMultipliers.put(conn))
  end

  put "/v1/comma/admin/billing/package-multipliers/purchasable" do
    admin_models_result(conn, CommaWeb.AdminPackageMultipliers.put_purchasable(conn))
  end

  get "/v1/comma/admin/models/providers" do
    with_admin_query(conn, fn -> admin_models_result(conn, CommaWeb.AdminModels.providers()) end)
  end

  get "/v1/comma/admin/models/providers/:id" do
    with_admin_query(conn, fn -> admin_models_result(conn, CommaWeb.AdminModels.provider(id)) end)
  end

  post "/v1/comma/admin/models/providers" do
    admin_models_result(conn, CommaWeb.AdminModels.write_provider(conn, :create))
  end

  patch "/v1/comma/admin/models/providers/:id" do
    admin_models_result(conn, CommaWeb.AdminModels.write_provider(conn, :update, id))
  end

  delete "/v1/comma/admin/models/providers/:id" do
    admin_models_result(conn, CommaWeb.AdminModels.write_provider(conn, :delete, id))
  end

  get "/v1/comma/admin/models/catalog" do
    with_admin_query(conn, fn -> admin_models_result(conn, CommaWeb.AdminModels.catalog()) end)
  end

  get "/v1/comma/admin/models/platform-defaults" do
    with_admin_query(conn, fn -> admin_models_result(conn, CommaWeb.AdminModels.defaults()) end)
  end

  put "/v1/comma/admin/models/platform-defaults" do
    admin_models_result(conn, CommaWeb.AdminModels.put_defaults(conn))
  end

  post "/v1/comma/admin/models/preview" do
    with_admin_query(conn, fn ->
      admin_models_result(conn, CommaWeb.AdminModels.preview(conn.body_params || %{}))
    end)
  end

  get "/v1/comma/admin/billing/package-versions" do
    with_admin_query(conn, fn ->
      surface = conn.query_params["surface"] || "comma"
      redeem_catalog? = surface == "comma" and conn.query_params["purpose"] != "workspace_credit"

      with {:ok, %{data: versions}} <-
             BillingCommerce.list_package_versions(%{
               surface: surface,
               issuable_only?: true,
               latest_per_package?: not redeem_catalog?
             }),
           {:ok, versions} <- redeem_package_versions(redeem_catalog?, versions) do
        send_json(conn, 200, %{"data" => Enum.map(versions, &public_package_version/1)})
      else
        {:error, reason} ->
          send_error(conn, 500, reason)
      end
    end)
  end

  post "/v1/comma/admin/billing/redeem-codes" do
    attrs = conn.body_params || %{}
    target = "#{attrs["package_code"]}:#{attrs["package_version"]}"

    result =
      run_redeem_command(
        conn,
        "create_redeem_code",
        "redeem_code",
        target,
        &BillingCommerce.RedeemCodeCommands.prepare_human_create/3,
        &BillingCommerce.RedeemCodeCommands.legacy_create/1,
        fn command ->
          BillingCommerce.RedeemCodes.create_code(command, &authorize_redeem_package/1)
        end
      )

    case result do
      {:ok, code} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(201, public_redeem_code(code, include_plaintext?: true))

      {:error, reason} ->
        admin_command_error(conn, reason)
    end
  end

  get "/v1/comma/admin/billing/redeem-codes" do
    with_admin_query(conn, fn ->
      case BillingCommerce.list_redeem_codes(%{
             "limit" => parse_int(conn.query_params["limit"], 100)
           }) do
        {:ok, %{data: codes}} ->
          send_json(conn, 200, %{"data" => Enum.map(codes, &public_redeem_code/1)})

        {:error, reason} ->
          send_error(conn, 500, reason)
      end
    end)
  end

  post "/v1/comma/admin/billing/redeem-codes/:id/disable" do
    result =
      run_redeem_command(
        conn,
        "disable_redeem_code",
        "redeem_code",
        id,
        fn attrs, actor, contract ->
          BillingCommerce.RedeemCodeCommands.prepare_human_disable(
            id,
            attrs,
            actor,
            contract
          )
        end,
        fn attrs ->
          attrs
          |> Map.put("id", id)
          |> BillingCommerce.RedeemCodeCommands.legacy_disable()
        end,
        &BillingCommerce.disable_redeem_code/1
      )

    case result do
      {:ok, code} -> send_json(conn, 200, public_redeem_code(code))
      {:error, reason} -> admin_command_error(conn, reason)
    end
  end

  get "/v1/comma/admin/billing/redemptions" do
    with_admin_query(conn, fn ->
      attrs = %{
        "redeem_code_id" => conn.query_params["redeem_code_id"],
        "limit" => parse_int(conn.query_params["limit"], 100)
      }

      case BillingCommerce.list_redemptions(attrs) do
        {:ok, %{data: redemptions}} ->
          send_json(conn, 200, %{"data" => Enum.map(redemptions, &public_redemption/1)})

        {:error, :invalid_redeem_code_id} ->
          send_error(conn, 400, :invalid_redeem_code_id)

        {:error, reason} ->
          send_error(conn, 500, reason)
      end
    end)
  end

  post "/v1/comma/admin/billing/redeem-codes/apply" do
    attrs = conn.body_params || %{}
    billing_account_id = attrs["billing_account_id"] |> to_string() |> String.trim()

    result =
      run_redeem_command(
        conn,
        "apply_redeem_code",
        "billing_account",
        billing_account_id,
        &BillingCommerce.RedeemCodeCommands.prepare_human_apply/3,
        &BillingCommerce.RedeemCodeCommands.legacy_apply/1,
        &apply_redeem_code/1
      )

    case result do
      {:ok, result} -> send_json(conn, 201, public_redemption_result(result))
      {:error, reason} -> redeem_command_error(conn, reason)
    end
  end

  get "/v1/comma/integrations/telegram/connect/callback" do
    conn = fetch_query_params(conn)
    state = conn.query_params["state"]

    owner_user_id =
      with {:ok, attempt} <- Comma.TelegramLinks.peek_oidc_attempt(state || ""),
           do: attempt.owner_user_id,
           else: (_ -> nil)

    if CommaWeb.OAuthConnectBinding.authorizes?(conn, "telegram", state, owner_user_id) do
      telegram_connect_callback(conn, state)
    else
      send_telegram_callback_page(conn, false, state, nil, :connect_not_started_by_this_browser)
    end
  end

  defp telegram_connect_callback(conn, state) do
    case CommaWeb.TelegramIntegration.complete_connect(
           conn.query_params["code"],
           state
         ) do
      {:ok, link} ->
        send_telegram_callback_page(conn, true, conn.query_params["state"], link["workspace_id"])

      {:error, reason} ->
        send_telegram_callback_page(conn, false, conn.query_params["state"], nil, reason)
    end
  end

  post "/v1/comma/integrations/telegram/webhook" do
    presented = get_req_header(conn, "x-telegram-bot-api-secret-token")

    if match?([secret] when is_binary(secret), presented) and
         CommaWeb.TelegramBot.verify_webhook_secret(hd(presented)) do
      result =
        CommaWeb.TelegramTelemetry.observe(:telegram_webhook, fn ->
          CommaWeb.TelegramIntegration.handle_webhook(conn.body_params || %{})
        end)

      case result do
        :ok -> send_json(conn, 200, %{ok: true})
        {:error, _reason} -> send_error(conn, 503, :telegram_delivery_unavailable)
      end
    else
      send_error(conn, 401, :unauthorized)
    end
  end

  # Photon iMessage webhooks wake the Photon receiver. Authenticated by the
  # destination's HMAC signature over the raw body; see docs/messaging-voice.md.
  post "/v1/comma/integrations/imessage/photon/webhook" do
    result =
      CommaWeb.IMessageIntegration.photon_webhook(
        conn.assigns[:raw_body] || "",
        conn |> get_req_header("webhook-id") |> List.first(""),
        conn |> get_req_header("webhook-timestamp") |> List.first(""),
        conn |> get_req_header("webhook-signature") |> Enum.join(" ")
      )

    case result do
      :ok -> send_json(conn, 200, %{ok: true})
      {:error, :unauthorized} -> send_error(conn, 401, :unauthorized)
      {:error, _reason} -> send_error(conn, 503, :imessage_unavailable)
    end
  end

  # Comma's LINE Official Account. Authenticated by LINE's HMAC signature over
  # the raw body under the channel secret; see docs/messaging-voice.md.
  post "/v1/comma/integrations/line/webhook" do
    result =
      CommaWeb.LineIntegration.handle_webhook(
        conn.assigns[:raw_body] || "",
        conn.req_headers,
        conn.body_params || %{}
      )

    case result do
      :ok -> send_json(conn, 200, %{ok: true})
      {:error, :unauthorized} -> send_error(conn, 401, :unauthorized)
      {:error, :invalid_line_payload} -> send_error(conn, 400, :invalid_line_payload)
      {:error, _reason} -> send_error(conn, 503, :line_delivery_unavailable)
    end
  end

  # Linear agent webhooks (CommaWeb.LinearIntegration). Authenticated by the
  # application's HMAC signature over the raw body; see docs/tools-integrations.md.
  post "/v1/comma/integrations/linear/webhook" do
    result =
      CommaWeb.LinearIntegration.handle_webhook(
        conn.assigns[:raw_body] || "",
        get_req_header(conn, "linear-signature"),
        conn.body_params || %{}
      )

    case result do
      :ok -> send_json(conn, 200, %{ok: true})
      {:error, :ignored} -> send_json(conn, 200, %{ok: true, ignored: true})
      {:error, :unauthorized} -> send_error(conn, 401, :unauthorized)
      {:error, :linear_agent_unavailable} -> send_error(conn, 503, :linear_agent_unavailable)
      {:error, _reason} -> send_error(conn, 503, :linear_delivery_unavailable)
    end
  end

  get "/v1/comma/integrations/linear/connect/callback" do
    conn = fetch_query_params(conn)
    state = conn.query_params["state"]

    owner_user_id =
      with {:ok, attempt} <- Comma.LinearInstallations.peek_attempt(state || ""),
           do: attempt.owner_user_id,
           else: (_ -> nil)

    if CommaWeb.OAuthConnectBinding.authorizes?(conn, "linear", state, owner_user_id) do
      linear_connect_callback(conn, state)
    else
      send_linear_callback_page(conn, false, state, nil, :connect_not_started_by_this_browser)
    end
  end

  defp linear_connect_callback(conn, state) do
    case CommaWeb.LinearIntegration.complete_connect(conn.query_params["code"], state) do
      # The person is known; their organization still needs Comma installed:
      # on to that authorization in the same window, whose binding cookie the
      # redirect plants for the install attempt's own state.
      {:ok, %{"outcome" => "install", "authorization_url" => url}} ->
        conn
        |> CommaWeb.OAuthConnectBinding.put_cookie(
          "linear",
          CommaWeb.OAuthConnectBinding.state_from_url(url)
        )
        |> put_resp_header("cache-control", "no-store")
        |> put_resp_header("location", url)
        |> send_resp(302, "")

      {:ok, result} ->
        send_linear_callback_page(conn, true, state, result["workspace_id"])

      {:error, reason} ->
        send_linear_callback_page(conn, false, state, nil, reason)
    end
  end

  # Station control plane (CommaWeb.StationEndpoints). Install, releases and
  # enrollment are public; connect and notify are station-signed.
  get "/stations/install.sh" do
    CommaWeb.StationEndpoints.install_script(conn)
  end

  get "/stations/releases/station.json" do
    CommaWeb.StationEndpoints.releases(conn)
  end

  get "/stations/releases/station-beta.json" do
    CommaWeb.StationEndpoints.beta_releases(conn)
  end

  post "/v1/comma/stations/enroll" do
    CommaWeb.StationEndpoints.enroll(conn)
  end

  get "/v1/comma/stations/connect" do
    CommaWeb.StationEndpoints.connect(conn)
  end

  post "/v1/comma/stations/notify" do
    CommaWeb.StationEndpoints.notify(conn)
  end

  post "/v1/comma/stations/mcp" do
    CommaWeb.StationMcp.handle(conn)
  end

  get "/v1/comma/station-relay" do
    CommaWeb.StationEndpoints.relay(conn)
  end

  get "/v1/comma/whiteboard-realtime" do
    CommaWeb.WhiteboardRealtimeSocket.upgrade(conn)
  end

  post "/v1/comma/workspaces/:workspace_id/station-relay", workspace_policy: :operation do
    CommaWeb.StationEndpoints.relay_ticket(conn, workspace_id)
  end

  get "/v1/comma/stations/me" do
    CommaWeb.StationEndpoints.me(conn)
  end

  post "/v1/comma/workspaces/:workspace_id/stations/enrollments", workspace_policy: :operation do
    CommaWeb.StationEndpoints.create_enrollment(conn, workspace_id)
  end

  get "/v1/comma/workspaces/:workspace_id/stations", workspace_policy: :operation do
    CommaWeb.StationEndpoints.list(conn, workspace_id)
  end

  get "/v1/comma/workspaces/:workspace_id/stations/events", workspace_policy: :operation do
    CommaWeb.StationEndpoints.events(conn, workspace_id)
  end

  patch "/v1/comma/workspaces/:workspace_id/stations/:station_id", workspace_policy: :operation do
    CommaWeb.StationEndpoints.rename(conn, workspace_id, station_id)
  end

  delete "/v1/comma/workspaces/:workspace_id/stations/:station_id",
    workspace_policy: :operation do
    CommaWeb.StationEndpoints.delete(conn, workspace_id, station_id)
  end

  post "/v1/comma/workspaces/:workspace_id/station-credential", workspace_policy: :operation do
    CommaWeb.StationEndpoints.credential(conn, workspace_id)
  end

  # Collaborative Tasks: a Task the Workspace owner hosts with people of their
  # People (CommaWeb.CollaborationEndpoints).
  post "/v1/comma/workspaces/:workspace_id/collaborations", workspace_policy: :operation do
    CommaWeb.CollaborationEndpoints.start(conn, workspace_id)
  end

  get "/v1/comma/workspaces/:workspace_id/collaborations/:task_id/members",
    workspace_policy: :operation do
    CommaWeb.CollaborationEndpoints.members(conn, workspace_id, task_id)
  end

  post "/v1/comma/workspaces/:workspace_id/collaborations/:task_id/members",
    workspace_policy: :operation do
    CommaWeb.CollaborationEndpoints.add_members(conn, workspace_id, task_id)
  end

  delete "/v1/comma/workspaces/:workspace_id/collaborations/:task_id/members/:user_id",
    workspace_policy: :operation do
    CommaWeb.CollaborationEndpoints.remove(conn, workspace_id, task_id, user_id)
  end

  post "/v1/comma/workspaces/:workspace_id/collaborations/:task_id/members/:member_id/resend",
    workspace_policy: :operation do
    CommaWeb.CollaborationEndpoints.resend(conn, workspace_id, task_id, member_id)
  end

  get "/v1/comma/collaborations" do
    CommaWeb.CollaborationEndpoints.list(conn)
  end

  post "/v1/comma/collaborations/:id/accept" do
    CommaWeb.CollaborationEndpoints.accept(conn, id)
  end

  post "/v1/comma/collaborations/:id/decline" do
    CommaWeb.CollaborationEndpoints.decline(conn, id)
  end

  post "/v1/comma/collaborations/:id/leave" do
    CommaWeb.CollaborationEndpoints.leave(conn, id)
  end

  get "/v1/comma/collaborations/:group_id/:task_id/members/:user_id/avatar/:avatar_id" do
    CommaWeb.CollaborationEndpoints.member_avatar(conn, group_id, task_id, user_id, avatar_id)
  end

  # A member's one Task, as the Group's own routes serve it to the Workspace.
  get "/v1/comma/collaborations/:group_id/:task_id" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.member_get(
             user,
             session,
             group_id,
             task_id,
             [message_limit: parse_int(conn.query_params["message_limit"], 1000)] ++
               conversation_resume_options(conn)
           ) do
        {:ok, conversation} -> send_json_with_etag(conn, 200, conversation)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/collaborations/:group_id/:task_id/messages" do
    with_user(conn, fn user, session ->
      page_opts =
        [
          before: conn.query_params["before"],
          after: conn.query_params["after"],
          around: conn.query_params["around"],
          limit: conn.query_params["limit"],
          view: conn.query_params["view"]
        ]
        |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)

      case Comma.Conversations.member_message_page(user, session, group_id, task_id, page_opts) do
        {:ok, page} -> send_json_with_etag(conn, 200, message_page_json(page))
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/collaborations/:group_id/:task_id/messages" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.member_send_message(
             user,
             session,
             group_id,
             task_id,
             conn.body_params || %{},
             conversation_transcript_options(conn)
           ) do
        {:ok, conversation} -> send_json(conn, 202, conversation)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  # An attachment of a message of the member's one Task: what anyone sends into
  # it is the Task's, so its members read it as its host does. Nothing else of
  # the host's Group (its Drive, other Tasks' files) is reachable here.
  get "/v1/comma/collaborations/:group_id/:task_id/messages/:message_id/attachments/:index" do
    with_user(conn, fn user, session ->
      with {:ok, attachment} <-
             open_member_attachment(user, session, group_id, task_id, message_id, index),
           {:ok, conn} <-
             conn
             |> put_resp_header("cache-control", "private, no-store")
             |> CommaWeb.AttachmentDownload.send(attachment) do
        conn
      else
        {:error, reason} -> group_file_read_error(conn, reason)
      end
    end)
  end

  # A read-only GitHub repository snapshot in a Team Workspace's Task together,
  # imported with the person's own GitHub account (CommaWeb.CollaborationRepoSnapshots).
  post "/v1/comma/collaborations/:group_id/:task_id/repo-snapshots" do
    CommaWeb.CollaborationRepoSnapshots.import(conn, group_id, task_id)
  end

  delete "/v1/comma/collaborations/:group_id/:task_id/repo-snapshots/:slug" do
    CommaWeb.CollaborationRepoSnapshots.remove(conn, group_id, task_id, slug)
  end

  # A sandbox's change to a snapshot as a diff, and as a pull request the
  # person opens with their own GitHub account.
  post "/v1/comma/collaborations/:group_id/:task_id/repo-snapshots/:slug/pr-preview" do
    CommaWeb.CollaborationRepoSnapshots.preview(conn, group_id, task_id, slug)
  end

  post "/v1/comma/collaborations/:group_id/:task_id/repo-snapshots/:slug/pull-requests" do
    CommaWeb.CollaborationRepoSnapshots.open_pull_request(conn, group_id, task_id, slug)
  end

  # A read-only Feishu or Lark document snapshot in a Team Workspace's Task
  # together, read with the person's own sign-in (CommaWeb.CollaborationDocImports).
  post "/v1/comma/collaborations/:group_id/:task_id/doc-imports" do
    CommaWeb.CollaborationDocImports.import(conn, group_id, task_id)
  end

  delete "/v1/comma/collaborations/:group_id/:task_id/doc-imports/:slug" do
    CommaWeb.CollaborationDocImports.remove(conn, group_id, task_id, slug)
  end

  # A file into a Task together's own folder, by its host or a member: the raw
  # body, named by `name`. Nothing of it reaches the host's Drive.
  post "/v1/comma/collaborations/:group_id/:task_id/files" do
    with_user(conn, fn user, session ->
      with {:ok, workspace} <- task_files_scope(user, session, group_id, task_id),
           {:ok, workspace} <- Comma.Salix.Client.impl().resolve_workspace_scope(workspace),
           {:ok, body, conn} <- read_task_file_body(conn),
           true <- byte_size(body) > 0 || {:error, :file_required},
           {:ok, file} <-
             Comma.Salix.Client.impl().write_task_file(
               workspace,
               task_id,
               conn.query_params["name"] || "file",
               body
             ) do
        send_json(conn, 201, file)
      else
        {:error, reason} ->
          comma_error(conn, reason)
      end
    end)
  end

  # The Task's own folder, for its host and members: without `path` the list
  # of what is in it, with `path` one file of it.
  get "/v1/comma/collaborations/:group_id/:task_id/files" do
    if conn.query_params["path"] in [nil, ""],
      do: list_task_folder(conn, group_id, task_id),
      else: read_task_folder_file(conn, group_id, task_id)
  end

  defp list_task_folder(conn, group_id, task_id) do
    with_user(conn, fn user, session ->
      with {:ok, workspace} <- task_files_scope(user, session, group_id, task_id),
           {:ok, workspace} <- Comma.Salix.Client.impl().resolve_workspace_scope(workspace),
           {:ok, files} <- Comma.Salix.Client.impl().list_task_folder(workspace, task_id) do
        conn
        |> put_resp_header("cache-control", "private, no-store")
        |> send_json(200, %{"files" => files})
      else
        {:error, reason} -> group_file_read_error(conn, reason)
      end
    end)
  end

  defp read_task_folder_file(conn, group_id, task_id) do
    with_user(conn, fn user, session ->
      with {:ok, workspace} <- task_files_scope(user, session, group_id, task_id),
           {:ok, workspace} <- Comma.Salix.Client.impl().resolve_workspace_scope(workspace),
           {:ok, file} <-
             Comma.Salix.Client.impl().open_task_file(
               workspace,
               task_id,
               conn.query_params["path"] || ""
             ),
           {:ok, conn} <-
             conn
             |> put_resp_header("cache-control", "private, no-store")
             |> CommaWeb.TaskFileDownload.send(file) do
        conn
      else
        {:error, reason} -> group_file_read_error(conn, reason)
      end
    end)
  end

  # Its media URL, as the Group's route mints one for the host.
  post "/v1/comma/collaborations/:group_id/:task_id/messages/:message_id/attachments/:index/media" do
    with_user(conn, fn user, session ->
      ttl = Comma.ConversationAttachments.media_ttl_seconds()

      with {:ok, attachment} <-
             open_member_attachment(user, session, group_id, task_id, message_id, index),
           {:ok, url} <- Comma.ConversationAttachments.presign(attachment, ttl) do
        send_json(conn, 200, %{
          "url" => url,
          "expires_at" => SystemsClock.system_time(:second) + ttl
        })
      else
        {:error, reason} -> group_file_read_error(conn, reason)
      end
    end)
  end

  # The member's change stream of their one Task: it says only when this Task
  # changed, and it ends once their membership does.
  get "/v1/comma/collaborations/:group_id/:task_id/events" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.member_list_events(user, session, group_id, task_id) do
        {:ok, stream_context} ->
          send_task_list_sse(
            conn,
            stream_context,
            task_list_sse_wait_ms(conn.query_params["wait"])
          )

        {:error, reason} ->
          conversation_error(conn, reason)
      end
    end)
  end

  # One Message of the caller's own chat or Task, sent into a Team
  # Workspace's Task together they are in: one way, as their own words.
  post "/v1/comma/collaborations/:group_id/:task_id/forwards" do
    CommaWeb.CollaborationEndpoints.forward(conn, group_id, task_id)
  end

  get "/v1/comma/collaborations/:group_id/:task_id/apps/:app_id/versions/:version/bundle" do
    CommaWeb.MiniAppEndpoints.collaboration_bundle(conn, group_id, task_id, app_id, version)
  end

  get "/v1/comma/collaborations/:group_id/:task_id/whiteboard" do
    CommaWeb.Whiteboards.collab_show(conn, group_id, task_id)
  end

  put "/v1/comma/collaborations/:group_id/:task_id/whiteboard" do
    CommaWeb.Whiteboards.collab_put(conn, group_id, task_id)
  end

  post "/v1/comma/collaborations/:group_id/:task_id/whiteboard/realtime-ticket" do
    CommaWeb.Whiteboards.collab_realtime_ticket(conn, group_id, task_id)
  end

  post "/v1/comma/collaborations/:group_id/:task_id/whiteboard/image-ops" do
    CommaWeb.Whiteboards.collab_image_op(conn, group_id, task_id)
  end

  post "/v1/comma/collaborations/:group_id/:task_id/whiteboard/video-export" do
    CommaWeb.Whiteboards.collab_video_export(conn, group_id, task_id)
  end

  get "/v1/comma/collaborations/:group_id/:task_id/whiteboard/uploads/:name" do
    CommaWeb.Whiteboards.collab_upload(conn, group_id, task_id, name)
  end

  post "/v1/comma/collaborations/:group_id/:task_id/whiteboard/pin-attachment" do
    CommaWeb.Whiteboards.collab_pin_attachment(conn, group_id, task_id)
  end

  post "/v1/comma/collaborations/:group_id/:task_id/whiteboard/uploads" do
    CommaWeb.Whiteboards.collab_upload_media(conn, group_id, task_id)
  end

  post "/v1/comma/collaborations/:group_id/:task_id/whiteboard/media-normalize" do
    CommaWeb.Whiteboards.collab_normalize_media(conn, group_id, task_id)
  end

  get "/v1/comma/workspaces/:workspace_id/cft-swarm-targets", workspace_policy: :operation do
    CommaWeb.SwarmTaskRequestEndpoints.targets(conn, workspace_id)
  end

  post "/v1/comma/workspaces/:workspace_id/swarm-requests", workspace_policy: :operation do
    CommaWeb.SwarmTaskRequestEndpoints.create(conn, workspace_id)
  end

  get "/v1/comma/workspaces/:workspace_id/swarm-requests", workspace_policy: :operation do
    CommaWeb.SwarmTaskRequestEndpoints.list(conn, workspace_id)
  end

  get "/v1/comma/workspaces/:workspace_id/swarm-requests/:request_id",
    workspace_policy: :operation do
    CommaWeb.SwarmTaskRequestEndpoints.show(conn, workspace_id, request_id)
  end

  # Task Requests: another person asks this Workspace for a Task
  # (CommaWeb.TaskRequestEndpoints).
  get "/v1/comma/workspaces/:workspace_id/task-request-grants", workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.list_grants(conn, workspace_id)
  end

  post "/v1/comma/workspaces/:workspace_id/task-request-grants", workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.create_invite(conn, workspace_id)
  end

  patch "/v1/comma/workspaces/:workspace_id/task-request-grants/:grant_id",
    workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.update_grant(conn, workspace_id, grant_id)
  end

  delete "/v1/comma/workspaces/:workspace_id/task-request-grants/:grant_id",
    workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.revoke_grant(conn, workspace_id, grant_id)
  end

  get "/v1/comma/workspaces/:workspace_id/task-request-grants/:grant_id/avatar/:avatar_id",
    workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.grant_avatar(conn, workspace_id, grant_id, avatar_id)
  end

  # A Team Workspace owner's blocks of colleagues (Comma.TaskRequests.block_colleague/4).
  get "/v1/comma/workspaces/:workspace_id/task-request-blocks", workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.list_blocked(conn, workspace_id)
  end

  post "/v1/comma/workspaces/:workspace_id/task-request-blocks", workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.block_colleague(conn, workspace_id)
  end

  delete "/v1/comma/workspaces/:workspace_id/task-request-blocks/:user_id",
    workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.unblock_colleague(conn, workspace_id, user_id)
  end

  get "/v1/comma/workspaces/:workspace_id/task-request-own", workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.own_mode(conn, workspace_id)
  end

  patch "/v1/comma/workspaces/:workspace_id/task-request-own", workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.set_own_mode(conn, workspace_id)
  end

  get "/v1/comma/workspaces/:workspace_id/task-requests", workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.list_incoming(conn, workspace_id)
  end

  get "/v1/comma/workspaces/:workspace_id/task-requests/:request_id",
    workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.incoming_detail(conn, workspace_id, request_id)
  end

  post "/v1/comma/workspaces/:workspace_id/task-requests/:request_id/accept",
    workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.accept(conn, workspace_id, request_id)
  end

  get "/v1/comma/workspaces/:workspace_id/task-requests/:request_id/sender-avatar/:avatar_id",
    workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.sender_avatar(conn, workspace_id, request_id, avatar_id)
  end

  post "/v1/comma/workspaces/:workspace_id/task-requests/:request_id/decline",
    workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.decline(conn, workspace_id, request_id)
  end

  post "/v1/comma/workspaces/:workspace_id/task-requests/:request_id/archive",
    workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.archive_incoming(conn, workspace_id, request_id)
  end

  post "/v1/comma/workspaces/:workspace_id/task-requests/:request_id/cft-reply/publish",
    workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.publish_cft_reply(conn, workspace_id, request_id)
  end

  post "/v1/comma/workspaces/:workspace_id/task-requests/:request_id/cft-reply/suppress",
    workspace_policy: :operation do
    CommaWeb.TaskRequestEndpoints.suppress_cft_reply(conn, workspace_id, request_id)
  end

  get "/v1/comma/task-request-invites/:token" do
    CommaWeb.TaskRequestEndpoints.invite(conn, token)
  end

  post "/v1/comma/task-request-invites/:token/accept" do
    CommaWeb.TaskRequestEndpoints.accept_invite(conn, token)
  end

  get "/v1/comma/provider-link-requests/:token" do
    CommaWeb.TaskRequestEndpoints.link_preview(conn, token)
  end

  post "/v1/comma/provider-link-requests/:token/accept" do
    CommaWeb.TaskRequestEndpoints.accept_link(conn, token)
  end

  get "/v1/comma/provider-links" do
    CommaWeb.TaskRequestEndpoints.links(conn)
  end

  delete "/v1/comma/provider-links/:link_id" do
    CommaWeb.TaskRequestEndpoints.remove_link(conn, link_id)
  end

  get "/v1/comma/task-request-targets" do
    CommaWeb.TaskRequestEndpoints.targets(conn)
  end

  post "/v1/comma/task-request-targets/:grant_id/requests" do
    CommaWeb.TaskRequestEndpoints.send_request(conn, grant_id)
  end

  get "/v1/comma/sent-task-requests" do
    CommaWeb.TaskRequestEndpoints.sent(conn)
  end

  get "/v1/comma/sent-task-requests/:request_id" do
    CommaWeb.TaskRequestEndpoints.get_sent(conn, request_id)
  end

  get "/v1/comma/task-request-targets/:grant_id/avatar/:avatar_id" do
    CommaWeb.TaskRequestEndpoints.target_avatar(conn, grant_id, avatar_id)
  end

  get "/v1/comma/sent-task-requests/:request_id/recipient-avatar/:avatar_id" do
    CommaWeb.TaskRequestEndpoints.recipient_avatar(conn, request_id, avatar_id)
  end

  patch "/v1/comma/sent-task-requests/:request_id" do
    CommaWeb.TaskRequestEndpoints.update_sent(conn, request_id)
  end

  post "/v1/comma/sent-task-requests/:request_id/withdraw" do
    CommaWeb.TaskRequestEndpoints.withdraw(conn, request_id)
  end

  delete "/v1/comma/sent-task-requests/:request_id" do
    CommaWeb.TaskRequestEndpoints.hide_sent(conn, request_id)
  end

  # Coding sessions: Tasks that run on a cloud sandbox (CommaWeb.Coding.Endpoints).
  get "/v1/comma/workspaces/:workspace_id/coding/repo-owners", workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.repo_owners(conn, workspace_id)
  end

  get "/v1/comma/workspaces/:workspace_id/coding/repo-search", workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.repo_search(conn, workspace_id)
  end

  get "/v1/comma/workspaces/:workspace_id/coding/repos", workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.repos(conn, workspace_id)
  end

  get "/v1/comma/workspaces/:workspace_id/coding/repos/:owner/:name/branches",
    workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.branches(conn, workspace_id, owner, name)
  end

  post "/v1/comma/workspaces/:workspace_id/coding/sessions", workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.start(conn, workspace_id)
  end

  post "/v1/comma/workspaces/:workspace_id/tasks", workspace_policy: :operation do
    CommaWeb.WindowTasks.start(conn, workspace_id)
  end

  post "/v1/comma/workspaces/:workspace_id/whiteboards/:board_id/image-ops",
    workspace_policy: :operation do
    CommaWeb.Whiteboards.run_image_op(conn, workspace_id, board_id)
  end

  post "/v1/comma/workspaces/:workspace_id/whiteboards/:board_id/video-export",
    workspace_policy: :operation do
    CommaWeb.Whiteboards.export_video(conn, workspace_id, board_id)
  end

  post "/v1/comma/workspaces/:workspace_id/whiteboards/:board_id/media-normalize",
    workspace_policy: :operation do
    CommaWeb.Whiteboards.normalize_media(conn, workspace_id, board_id)
  end

  get "/v1/comma/workspaces/:workspace_id/coding/sessions/:task_id",
    workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.show(conn, workspace_id, task_id)
  end

  get "/v1/comma/workspaces/:workspace_id/coding/sessions/:task_id/changes",
    workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.changes(conn, workspace_id, task_id)
  end

  get "/v1/comma/workspaces/:workspace_id/coding/sessions/:task_id/history",
    workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.history(conn, workspace_id, task_id)
  end

  get "/v1/comma/workspaces/:workspace_id/coding/sessions/:task_id/pull-request",
    workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.pull_request_status(conn, workspace_id, task_id)
  end

  post "/v1/comma/workspaces/:workspace_id/coding/sessions/:task_id/pull-request",
    workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.pull_request(conn, workspace_id, task_id)
  end

  patch "/v1/comma/workspaces/:workspace_id/coding/sessions/:task_id/pull-request",
    workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.update_pull_request(conn, workspace_id, task_id)
  end

  post "/v1/comma/workspaces/:workspace_id/coding/sessions/:task_id/pull-request/merge",
    workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.merge_pull_request(conn, workspace_id, task_id)
  end

  get "/v1/comma/workspaces/:workspace_id/coding/sandbox/keepalive",
    workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.keepalive(conn, workspace_id)
  end

  post "/v1/comma/workspaces/:workspace_id/coding/sandbox/keepalive/release",
    workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.release_keepalive(conn, workspace_id)
  end

  get "/v1/comma/workspaces/:workspace_id/coding/tasks/:task_id/keepalive",
    workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.task_keepalive(conn, workspace_id, task_id)
  end

  put "/v1/comma/workspaces/:workspace_id/coding/tasks/:task_id/keepalive",
    workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.set_task_keepalive(conn, workspace_id, task_id)
  end

  delete "/v1/comma/workspaces/:workspace_id/coding/tasks/:task_id/keepalive",
    workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.delete_task_keepalive(conn, workspace_id, task_id)
  end

  post "/v1/comma/workspaces/:workspace_id/coding/sessions/:task_id/terminal",
    workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.terminal(conn, workspace_id, task_id)
  end

  post "/v1/comma/workspaces/:workspace_id/coding/sessions/:task_id/screen",
    workspace_policy: :operation do
    CommaWeb.Coding.Endpoints.screen(conn, workspace_id, task_id)
  end

  # Mini Apps (CommaWeb.MiniAppEndpoints).
  get "/v1/comma/workspaces/:workspace_id/apps", workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.list(conn, workspace_id)
  end

  post "/v1/comma/workspaces/:workspace_id/apps", workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.create(conn, workspace_id)
  end

  post "/v1/comma/workspaces/:workspace_id/apps/install", workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.install(conn, workspace_id)
  end

  post "/v1/comma/workspaces/:workspace_id/apps/remix", workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.remix(conn, workspace_id)
  end

  get "/v1/comma/workspaces/:workspace_id/apps/:app_id", workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.show(conn, workspace_id, app_id)
  end

  patch "/v1/comma/workspaces/:workspace_id/apps/:app_id", workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.update(conn, workspace_id, app_id)
  end

  delete "/v1/comma/workspaces/:workspace_id/apps/:app_id", workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.delete(conn, workspace_id, app_id)
  end

  post "/v1/comma/workspaces/:workspace_id/apps/:app_id/publish", workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.publish(conn, workspace_id, app_id)
  end

  post "/v1/comma/workspaces/:workspace_id/apps/:app_id/rollback", workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.rollback(conn, workspace_id, app_id)
  end

  post "/v1/comma/workspaces/:workspace_id/apps/:app_id/disable", workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.disable(conn, workspace_id, app_id)
  end

  post "/v1/comma/workspaces/:workspace_id/apps/:app_id/enable", workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.enable(conn, workspace_id, app_id)
  end

  get "/v1/comma/workspaces/:workspace_id/apps/:app_id/link", workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.get_link(conn, workspace_id, app_id)
  end

  put "/v1/comma/workspaces/:workspace_id/apps/:app_id/link", workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.put_link(conn, workspace_id, app_id)
  end

  delete "/v1/comma/workspaces/:workspace_id/apps/:app_id/link", workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.delete_link(conn, workspace_id, app_id)
  end

  post "/v1/comma/workspaces/:workspace_id/apps/:app_id/link/reset",
    workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.reset_link(conn, workspace_id, app_id)
  end

  put "/v1/comma/workspaces/:workspace_id/apps/:app_id/grants", workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.put_grants(conn, workspace_id, app_id)
  end

  put "/v1/comma/workspaces/:workspace_id/apps/:app_id/secrets/:name",
    workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.put_secret(conn, workspace_id, app_id, name)
  end

  delete "/v1/comma/workspaces/:workspace_id/apps/:app_id/secrets/:name",
    workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.delete_secret(conn, workspace_id, app_id, name)
  end

  delete "/v1/comma/workspaces/:workspace_id/apps/:app_id/install",
    workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.uninstall(conn, workspace_id, app_id)
  end

  post "/v1/comma/workspaces/:workspace_id/apps/:app_id/report", workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.report(conn, workspace_id, app_id)
  end

  get "/v1/comma/workspaces/:workspace_id/apps/:app_id/versions/:number/bundle",
    workspace_policy: :operation do
    CommaWeb.MiniAppEndpoints.version_bundle(conn, workspace_id, app_id, number)
  end

  get "/v1/comma/apps/links/:token" do
    CommaWeb.MiniAppEndpoints.link(conn, token)
  end

  get "/v1/comma/apps/links/:token/bundle" do
    CommaWeb.MiniAppEndpoints.link_bundle(conn, token)
  end

  post "/v1/comma/apps/:app_id/open" do
    CommaWeb.MiniAppEndpoints.open(conn, app_id)
  end

  post "/v1/comma/apps/:app_id/backend/*path" do
    CommaWeb.MiniAppEndpoints.backend(conn, app_id, path)
  end

  get "/v1/comma/apps/:app_id/storage/:scope" do
    CommaWeb.MiniAppEndpoints.storage_list(conn, app_id, scope)
  end

  get "/v1/comma/apps/:app_id/storage/:scope/*key" do
    CommaWeb.MiniAppEndpoints.storage_get(conn, app_id, scope, key)
  end

  put "/v1/comma/apps/:app_id/storage/:scope/*key" do
    CommaWeb.MiniAppEndpoints.storage_put(conn, app_id, scope, key)
  end

  delete "/v1/comma/apps/:app_id/storage/:scope/*key" do
    CommaWeb.MiniAppEndpoints.storage_delete(conn, app_id, scope, key)
  end

  post "/v1/comma/apps/:app_id/ai/chat" do
    CommaWeb.MiniAppEndpoints.ai_chat(conn, app_id)
  end

  post "/v1/comma/apps/:app_id/ai/decide" do
    CommaWeb.MiniAppEndpoints.ai_decide(conn, app_id)
  end

  post "/v1/comma/apps/:app_id/web/search" do
    CommaWeb.MiniAppEndpoints.web_search(conn, app_id)
  end

  get "/v1/comma/apps/:app_id/drive" do
    CommaWeb.MiniAppEndpoints.drive_list(conn, app_id)
  end

  get "/v1/comma/apps/:app_id/drive/file" do
    CommaWeb.MiniAppEndpoints.drive_read(conn, app_id)
  end

  put "/v1/comma/apps/:app_id/drive/file" do
    CommaWeb.MiniAppEndpoints.drive_write(conn, app_id)
  end

  delete "/v1/comma/apps/:app_id/drive/file" do
    CommaWeb.MiniAppEndpoints.drive_delete(conn, app_id)
  end

  get "/v1/comma/apps/:app_id/screenshots/:index" do
    CommaWeb.MiniAppEndpoints.screenshot(conn, app_id, index)
  end

  get "/v1/comma/apps/:app_id/icon" do
    CommaWeb.MiniAppEndpoints.icon(conn, app_id)
  end

  get "/v1/comma/apps/:app_id/cover" do
    CommaWeb.MiniAppEndpoints.cover(conn, app_id)
  end

  get "/v1/comma/apps/:app_id/author-avatar/:avatar_id" do
    CommaWeb.MiniAppEndpoints.author_avatar(conn, app_id, avatar_id)
  end

  post "/v1/comma/notifications/devices" do
    CommaWeb.NativePushEndpoints.register(conn, "device")
  end

  delete "/v1/comma/notifications/devices" do
    CommaWeb.NativePushEndpoints.unregister_device(conn)
  end

  post "/v1/comma/notifications/push-to-start" do
    CommaWeb.NativePushEndpoints.register(conn, "push_to_start")
  end

  post "/v1/comma/notifications/live-activities" do
    CommaWeb.NativePushEndpoints.register(conn, "live_activity")
  end

  delete "/v1/comma/notifications/registrations/:id" do
    CommaWeb.NativePushEndpoints.unregister(conn, id)
  end

  post "/v1/comma/notifications/live-statuses/push-to-start" do
    CommaWeb.LiveStatusEndpoints.register(conn, "push_to_start")
  end

  post "/v1/comma/notifications/live-statuses/tokens" do
    CommaWeb.LiveStatusEndpoints.register(conn, "live_activity")
  end

  delete "/v1/comma/notifications/live-statuses/registrations/:id" do
    CommaWeb.LiveStatusEndpoints.unregister(conn, id)
  end

  get "/v1/comma/groups/:group_id/live-activities" do
    CommaWeb.LiveStatusEndpoints.list(conn, group_id)
  end

  get "/v1/comma/groups/:group_id/task-activity" do
    CommaWeb.NativeNotificationStateEndpoints.activity(conn, group_id)
  end

  get "/v1/comma/groups/:group_id/router-notifications" do
    CommaWeb.NativeNotificationStateEndpoints.router(conn, group_id)
  end

  post "/v1/comma/groups/:group_id/router-notifications/read" do
    CommaWeb.NativeNotificationStateEndpoints.read(conn, group_id)
  end

  get "/v1/comma/workspaces" do
    with_user(conn, fn user, session ->
      case Comma.Workspaces.list_for_user(user["id"], session) do
        {:ok, workspaces} ->
          send_json(conn, 200, %{
            "data" => Enum.map(workspaces, &Comma.Workspaces.public/1),
            # The Team Workspace flag (`Comma.TeamWorkspaces.Availability`):
            # whether this User may create a Team Workspace.
            "can_create_team_workspace" => Comma.TeamWorkspaces.Availability.enabled_for?(user),
            # The Proactivity flag (`Comma.Proactivity.Availability`): whether
            # this User's clients offer Proactivity at all.
            "proactivity_enabled" => Comma.Proactivity.Availability.enabled_for?(user),
            "point_to_ask_enabled" => Comma.PointToAsk.Availability.enabled_for?(user),
            "home_spaces_enabled" => true
          })

        {:error, reason} ->
          comma_error(conn, reason)
      end
    end)
  end

  # Platform data: every model, and the request id each source uses for it.
  # With `workspace_id`, only the models that Workspace may choose: a Team
  # Workspace's org may limit them (`Comma.TeamModelPolicy`).
  get "/v1/comma/model-catalog" do
    with_user(conn, fn user, session ->
      with {:ok, models, cache} <- catalog_models(user, session, conn.params["workspace_id"]) do
        conn
        |> put_resp_header("cache-control", cache)
        |> send_json(200, %{
          "sources" =>
            Map.reject(SalixAgent.Models.sources(), fn {_id, source} ->
              source["platform_only"] == true
            end),
          "models" => models
        })
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  defp catalog_models(_user, _session, nil),
    do: {:ok, SalixAgent.Models.with_listed(), "private, max-age=300"}

  defp catalog_models(user, session, workspace_id) do
    with {:ok, workspace} <- Comma.Workspaces.authorize(user, session, workspace_id),
         {:ok, models} <- workspace_catalog(workspace) do
      {:ok, models, "no-store"}
    end
  end

  defp workspace_catalog(workspace) do
    if Capabilities.allowed?(workspace["kind"], :org_model_policy),
      do: Comma.TeamModelPolicy.platform_catalog_models(workspace["org_model_policy"]),
      else: {:ok, SalixAgent.Models.with_listed()}
  end

  post "/v1/comma/workspaces/:workspace_id/model-discovery",
    private: %{workspace_capability: :personal_llm_accounts} do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, result} <-
             SalixAgent.ModelDiscovery.discover(conn.body_params, workspace["salix_tenant_id"]) do
        send_json(conn, 200, result)
      else
        {:error, reason} when is_atom(reason) -> comma_error(conn, reason)
        {:error, _} -> send_error(conn, 502, :model_discovery_unavailable)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/subscription-accounts",
    private: %{workspace_capability: :workspace} do
    with_subscription_accounts(conn, workspace_id, fn workspace ->
      if Capabilities.allowed?(workspace["kind"], :personal_llm_accounts) do
        # Apps that know Profiles ask for them. Older apps get the accounts they can parse.
        view = if conn.params["view"] == "profiles", do: :all, else: :legacy

        SalixAgent.AccountPool.list(
          workspace["salix_tenant_id"],
          conn.params["after"] || "",
          view
        )
      else
        # Settings lists a Team Workspace's accounts as an empty page.
        {:ok, %{"accounts" => [], "next" => ""}}
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/subscription-accounts",
    private: %{workspace_capability: :personal_llm_accounts} do
    with_subscription_accounts(conn, workspace_id, fn %{"salix_tenant_id" => tenant} ->
      CommaWeb.SubscriptionAccounts.create(tenant, conn.body_params)
    end)
  end

  patch "/v1/comma/workspaces/:workspace_id/subscription-accounts/:id",
    private: %{workspace_capability: :personal_llm_accounts} do
    with_subscription_accounts(conn, workspace_id, fn %{"salix_tenant_id" => tenant} ->
      CommaWeb.SubscriptionAccounts.update(tenant, id, conn.body_params)
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/subscription-accounts/:id",
    private: %{workspace_capability: :personal_llm_accounts} do
    with_subscription_accounts(conn, workspace_id, fn %{"salix_tenant_id" => tenant} ->
      SalixAgent.AccountPool.delete(tenant, id, conn.body_params["version"])
    end)
  end

  # Nearby unprovisioned Comma devices that a member's phone found. A new one
  # gets a setup offer in Home (CommaWeb.DeviceSetupOffers).
  post "/v1/comma/workspaces/:workspace_id/nearby-devices", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case CommaWeb.DeviceSetupOffers.report(user, session, workspace_id, conn.body_params || %{}) do
        {:ok, result} -> send_json(conn, 202, result)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/nearby-devices/offers/:offer_id",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case CommaWeb.DeviceSetupOffers.get(user, session, workspace_id, offer_id) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/nearby-devices/offers/:offer_id",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case CommaWeb.DeviceSetupOffers.resolve(
             user,
             session,
             workspace_id,
             offer_id,
             conn.body_params || %{}
           ) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  # Saved secrets for devices on the user's network (miIO tokens). Values are
  # write-only: the agent saves them, and these routes list metadata and
  # delete.
  get "/v1/comma/workspaces/:workspace_id/device-secrets",
    private: %{workspace_capability: :workspace} do
    with_device_secrets(conn, workspace_id, fn group_id ->
      with {:ok, secrets} <- SalixAgent.DeviceSecrets.list(group_id),
           do: {:ok, %{"secrets" => secrets}}
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/device-secrets/:name",
    private: %{workspace_capability: :workspace} do
    with_device_secrets(conn, workspace_id, fn group_id ->
      case SalixAgent.DeviceSecrets.delete(group_id, name) do
        {:ok, nil} -> {:error, :not_found}
        {:ok, secret} -> {:ok, %{"deleted" => true, "secret" => secret}}
        {:error, :invalid_name} -> {:error, :not_found}
        error -> error
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/subscription-accounts/:id/quota/reset",
    private: %{workspace_capability: :personal_llm_accounts} do
    with_subscription_accounts(conn, workspace_id, fn %{"salix_tenant_id" => tenant} ->
      SalixAgent.AccountPool.reset_quota(tenant, id, conn.body_params)
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/subscription-accounts/:id/quota",
    private: %{workspace_capability: :personal_llm_accounts} do
    with_subscription_accounts(conn, workspace_id, fn %{"salix_tenant_id" => tenant} ->
      SalixAgent.AccountPool.quota(tenant, id)
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/subscription-accounts/oauth",
    private: %{workspace_capability: :personal_llm_accounts} do
    with_subscription_accounts(conn, workspace_id, fn %{"salix_tenant_id" => tenant} ->
      CommaWeb.SubscriptionAccounts.begin_oauth(tenant, conn.body_params)
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/subscription-accounts/oauth/:id",
    private: %{workspace_capability: :personal_llm_accounts} do
    with_subscription_accounts(conn, workspace_id, fn %{"salix_tenant_id" => tenant} ->
      CommaWeb.SubscriptionAccounts.complete_oauth(tenant, id, conn.body_params)
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/agent-models",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, result} <- Comma.Salix.Client.get_workspace_agent_models(workspace) do
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(200, member_agent_models(result))
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  # Kept only for old clients: desktop apps already shipped page through the
  # Workspace's Workers here. Settings > Models lists none now.
  get "/v1/comma/workspaces/:workspace_id/agent-models/workers",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, _workspace} <- authorize_workspace_route(conn, user, session, workspace_id) do
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(200, CommaWeb.SalixClient.empty_worker_page())
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/workspaces/:workspace_id/task-model",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, result} <-
             CommaWeb.SalixClient.update_workspace_task_model(
               workspace,
               conn.body_params["selection"]
             ) do
        conn |> put_resp_header("cache-control", "no-store") |> send_json(200, result)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/workspaces/:workspace_id/reply-style",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, result} <-
             CommaWeb.SalixClient.update_workspace_reply_style(
               workspace,
               conn.body_params["reply_style"]
             ) do
        conn |> put_resp_header("cache-control", "no-store") |> send_json(200, result)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/workspaces/:workspace_id/task-place",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      place = conn.body_params["place"]

      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           :ok <- workspace_station(user, session, workspace_id, place),
           {:ok, result} <- CommaWeb.SalixClient.update_workspace_task_place(workspace, place) do
        conn |> put_resp_header("cache-control", "no-store") |> send_json(200, result)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/workspaces/:workspace_id/agents/:agent_id/model",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, result} <-
             CommaWeb.SalixClient.update_user_workspace_agent_selection(
               workspace,
               agent_id,
               conn.body_params["selection"]
             ) do
        conn |> put_resp_header("cache-control", "no-store") |> send_json(200, result)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  patch "/v1/comma/workspaces/:workspace_id/agents/:agent_id",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, result} <-
             CommaWeb.SalixClient.rename_workspace_agent(
               workspace,
               agent_id,
               conn.body_params["name"]
             ) do
        conn |> put_resp_header("cache-control", "no-store") |> send_json(200, result)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/integrations/linear", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case CommaWeb.LinearIntegration.state(user, session, workspace_id) do
        {:ok, state} -> send_json(conn, 200, state)
        {:error, reason} -> linear_integration_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/integrations/linear/connect",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case CommaWeb.LinearIntegration.start_connect(
             user,
             session,
             workspace_id,
             conn.body_params["environment"]
           ) do
        {:ok, attempt} ->
          conn
          |> CommaWeb.OAuthConnectBinding.put_cookie(
            "linear",
            CommaWeb.OAuthConnectBinding.state_from_url(attempt["authorization_url"])
          )
          |> send_json(201, attempt)

        {:error, reason} ->
          linear_integration_error(conn, reason)
      end
    end)
  end

  patch "/v1/comma/workspaces/:workspace_id/integrations/linear", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case CommaWeb.LinearIntegration.update_settings(
             user,
             session,
             workspace_id,
             conn.body_params || %{}
           ) do
        {:ok, installation} -> send_json(conn, 200, installation)
        {:error, reason} -> linear_integration_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/integrations/linear", workspace_policy: :operation do
    conn = fetch_query_params(conn)
    scope = conn.query_params["scope"] || "member"

    with_user(conn, fn user, session ->
      case CommaWeb.LinearIntegration.disconnect(user, session, workspace_id, scope) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> linear_integration_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/integrations/telegram", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case CommaWeb.TelegramIntegration.state(user, session, workspace_id) do
        {:ok, state} -> send_json(conn, 200, state)
        {:error, reason} -> telegram_integration_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/integrations/telegram/connect",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case CommaWeb.TelegramIntegration.start_connect(
             user,
             session,
             workspace_id,
             conn.body_params["environment"]
           ) do
        {:ok, attempt} ->
          conn
          |> CommaWeb.OAuthConnectBinding.put_cookie(
            "telegram",
            CommaWeb.OAuthConnectBinding.state_from_url(attempt["authorization_url"])
          )
          |> send_json(201, attempt)

        {:error, reason} ->
          telegram_integration_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/integrations/telegram/connect",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.TelegramLinks.cancel_attempt(
             user,
             session,
             workspace_id,
             conn.body_params || %{}
           ) do
        {:ok, :ok} -> send_json(conn, 200, %{"cancelled" => true})
        {:error, reason} -> telegram_integration_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/integrations/telegram",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case CommaWeb.TelegramIntegration.disconnect(user, session, workspace_id) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> telegram_integration_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/integrations/wechat", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      wechat_result(conn, CommaWeb.WeChatIntegration.state(user, session, workspace_id))
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/integrations/wechat/connect",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      wechat_result(
        conn,
        CommaWeb.WeChatIntegration.start_connect(user, session, workspace_id),
        201
      )
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/integrations/wechat/connect/poll",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      wechat_result(
        conn,
        CommaWeb.WeChatIntegration.poll_connect(
          user,
          session,
          workspace_id,
          conn.body_params["attempt_id"],
          conn.body_params["verify_code"]
        )
      )
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/integrations/wechat/connect",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      wechat_result(
        conn,
        CommaWeb.WeChatIntegration.cancel_connect(
          user,
          session,
          workspace_id,
          conn.body_params["attempt_id"]
        )
      )
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/integrations/wechat", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      wechat_result(conn, CommaWeb.WeChatIntegration.disconnect(user, session, workspace_id))
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/integrations/imessage", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case CommaWeb.IMessageIntegration.state(user, session, workspace_id) do
        {:ok, state} -> send_json(conn, 200, state)
        {:error, reason} -> imessage_integration_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/integrations/imessage/connect",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case CommaWeb.IMessageIntegration.start_connect(
             user,
             session,
             workspace_id,
             conn.body_params || %{}
           ) do
        {:ok, attempt} -> send_json(conn, 201, attempt)
        {:error, reason} -> imessage_integration_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/integrations/imessage/connect",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.IMessageLinks.cancel_attempt(
             user,
             session,
             workspace_id,
             conn.body_params || %{}
           ) do
        {:ok, :ok} -> send_json(conn, 200, %{"cancelled" => true})
        {:error, reason} -> imessage_integration_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/integrations/imessage",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case CommaWeb.IMessageIntegration.disconnect(user, session, workspace_id) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> imessage_integration_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/integrations/line", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case CommaWeb.LineIntegration.state(user, session, workspace_id) do
        {:ok, state} -> send_json(conn, 200, state)
        {:error, reason} -> line_integration_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/integrations/line/connect",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case CommaWeb.LineIntegration.start_connect(user, session, workspace_id) do
        {:ok, attempt} -> send_json(conn, 201, attempt)
        {:error, reason} -> line_integration_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/integrations/line/connect",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case CommaWeb.LineIntegration.cancel_connect(user, session, workspace_id) do
        {:ok, :ok} -> send_json(conn, 200, %{"cancelled" => true})
        {:error, reason} -> line_integration_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/integrations/line", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case CommaWeb.LineIntegration.disconnect(user, session, workspace_id) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> line_integration_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/me/bootstrap" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, result} <- Comma.WorkspaceBootstrap.ensure_default(user["id"]) do
        case result["status"] do
          "ready" ->
            send_json(conn, 200, result)

          "provisioning" ->
            conn
            |> put_resp_header("retry-after", Integer.to_string(result["retry_after_seconds"]))
            |> send_json(202, result)
        end
      else
        {:error, reason} -> bootstrap_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces" do
    with_user(conn, fn user, session ->
      case Comma.Workspaces.create_for_session(user["id"], session, conn.body_params || %{}) do
        {:error, :forbidden} ->
          send_error(conn, 403, :forbidden)

        {:error, :workspace_creation_managed} ->
          send_error(conn, 409, :workspace_creation_managed)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/devices", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.Devices.computers(user, session, workspace_id, conn.query_params) do
        {:ok, page} -> send_json(conn, 200, page)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/devices/:device_id", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.Devices.get(user, session, workspace_id, device_id) do
        {:ok, device} -> send_json(conn, 200, device)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/devices/:device_id/probe",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.Devices.probe(user, session, workspace_id, device_id) do
        {:ok, device} -> send_json(conn, 200, device)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/workspaces/:workspace_id/devices/:device_id", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.Devices.rename(user, session, workspace_id, device_id, conn.body_params || %{}) do
        {:ok, device} -> send_json(conn, 200, device)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/devices/:device_id", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.Devices.remove(user, session, workspace_id, device_id) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/workspaces/:workspace_id/devices/:device_id/access",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.Devices.set_access(
             user,
             session,
             workspace_id,
             device_id,
             conn.body_params || %{}
           ) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/connector-token",
    private: %{workspace_capability: :local_computers} do
    with_user(conn, fn user, session ->
      case create_workspace_connector_token(
             conn,
             user,
             session,
             workspace_id,
             conn.body_params || %{},
             CommaWeb.StationOrigin.of(conn)
           ) do
        {:ok, token} -> send_json(conn, 201, public_connector_token(token))
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/connector-token",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      case revoke_workspace_connector_token(
             conn,
             user,
             session,
             workspace_id,
             conn.body_params || %{}
           ) do
        :ok -> send_json(conn, 200, %{"revoked" => true})
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  # ---- Inbound API keys (docs/product-features.md) ----
  #
  # Keys that let an external service post to this workspace's Router. The
  # workspace's default group owns them; the signed-in user is the creator the
  # key acts as.
  get "/v1/comma/workspaces/:workspace_id/router-api-keys",
    private: %{workspace_capability: :workspace} do
    with_router_api_keys(conn, workspace_id, fn workspace, _user ->
      Salix.Control.GroupApiKeys.list(
        workspace["default_group_id"],
        workspace["salix_tenant_id"]
      )
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/router-api-keys",
    private: %{workspace_capability: :workspace} do
    with_router_api_keys(conn, workspace_id, 201, fn workspace, user ->
      Salix.Control.GroupApiKeys.create(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        router_api_key_attrs(conn.body_params),
        "comma_user:" <> user["id"]
      )
    end)
  end

  patch "/v1/comma/workspaces/:workspace_id/router-api-keys/:key_id",
    private: %{workspace_capability: :workspace} do
    with_router_api_keys(conn, workspace_id, fn workspace, _user ->
      Salix.Control.GroupApiKeys.update(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        key_id,
        router_api_key_attrs(conn.body_params)
      )
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/router-api-keys/:key_id",
    private: %{workspace_capability: :workspace} do
    with_router_api_keys(conn, workspace_id, fn workspace, _user ->
      case Salix.Control.GroupApiKeys.delete(
             workspace["default_group_id"],
             workspace["salix_tenant_id"],
             key_id
           ) do
        :ok -> {:ok, %{"deleted" => true}}
        error -> error
      end
    end)
  end

  # ---- External API keys (docs/architecture/external-api.md) ----
  #
  # The `api` kind of the same Group API Key record. A key opens only the
  # external model API, which the workspace's billing account pays for. There
  # is no update: revoking a key deletes it.
  get "/v1/comma/workspaces/:workspace_id/api-keys",
    private: %{workspace_capability: :workspace} do
    with_external_api_keys(conn, workspace_id, fn workspace, _user ->
      Salix.Control.GroupApiKeys.list(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        "api"
      )
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/api-keys",
    private: %{workspace_capability: :workspace} do
    with_external_api_keys(conn, workspace_id, 201, fn workspace, user ->
      Salix.Control.GroupApiKeys.create(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        Map.take(conn.body_params, ["name", "expires_at"]),
        "comma_user:" <> user["id"],
        "api"
      )
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/api-keys/:key_id",
    private: %{workspace_capability: :workspace} do
    with_external_api_keys(conn, workspace_id, fn workspace, _user ->
      case Salix.Control.GroupApiKeys.delete(
             workspace["default_group_id"],
             workspace["salix_tenant_id"],
             key_id,
             "api"
           ) do
        :ok -> {:ok, %{"deleted" => true}}
        error -> error
      end
    end)
  end

  # ---- Voice (docs/messaging-voice.md) ----
  #
  # Voice agent API keys are the `voice` kind of the same Group API Key record
  # as inbound keys. A voice key opens only the voice readiness and session
  # routes of the workspace's default group; it acts as the signed-in creator.
  get "/v1/comma/workspaces/:workspace_id/voice-api-keys",
    private: %{workspace_capability: :voice} do
    with_voice_api_keys(conn, workspace_id, fn workspace, _user ->
      Salix.Control.GroupApiKeys.list(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        "voice"
      )
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/voice-api-keys",
    private: %{workspace_capability: :voice} do
    with_voice_api_keys(conn, workspace_id, 201, fn workspace, user ->
      Salix.Control.GroupApiKeys.create(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        router_api_key_attrs(conn.body_params),
        "comma_user:" <> user["id"],
        "voice"
      )
    end)
  end

  patch "/v1/comma/workspaces/:workspace_id/voice-api-keys/:key_id",
    private: %{workspace_capability: :voice} do
    with_voice_api_keys(conn, workspace_id, fn workspace, _user ->
      Salix.Control.GroupApiKeys.update(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        key_id,
        router_api_key_attrs(conn.body_params),
        "voice"
      )
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/voice-api-keys/:key_id",
    private: %{workspace_capability: :voice} do
    with_voice_api_keys(conn, workspace_id, fn workspace, _user ->
      case Salix.Control.GroupApiKeys.delete(
             workspace["default_group_id"],
             workspace["salix_tenant_id"],
             key_id,
             "voice"
           ) do
        :ok -> {:ok, %{"deleted" => true}}
        error -> error
      end
    end)
  end

  # The caller numbers verified for the workspace's default group, the
  # platform lines they call, their PINs and the platform readiness. An SMS
  # code proves each number; the PIN hash never leaves Salix.
  get "/v1/comma/workspaces/:workspace_id/integrations/voice",
    private: %{workspace_capability: :voice} do
    with_voice_numbers(conn, workspace_id, fn workspace, _user ->
      Salix.Control.VoiceNumbers.status(
        workspace["default_group_id"],
        workspace["salix_tenant_id"]
      )
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/integrations/voice/numbers/verify-start",
    private: %{workspace_capability: :voice} do
    with_voice_numbers(conn, workspace_id, fn workspace, _user ->
      Salix.Control.VoiceNumbers.verify_start(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        voice_number_attrs(conn.body_params, ["e164", "line"])
      )
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/integrations/voice/numbers/verify-check",
    private: %{workspace_capability: :voice} do
    with_voice_numbers(conn, workspace_id, fn workspace, _user ->
      Salix.Control.VoiceNumbers.verify_check(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        voice_number_attrs(conn.body_params, ["e164", "line", "code"])
      )
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/integrations/voice/numbers/:e164",
    private: %{workspace_capability: :voice} do
    with_voice_numbers(conn, workspace_id, fn workspace, _user ->
      Salix.Control.VoiceNumbers.remove_number(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        e164
      )
    end)
  end

  put "/v1/comma/workspaces/:workspace_id/integrations/voice/pin",
    private: %{workspace_capability: :voice} do
    with_voice_numbers(conn, workspace_id, fn workspace, _user ->
      Salix.Control.VoiceNumbers.set_pin(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        voice_number_attrs(conn.body_params, ["e164", "pin"])
      )
    end)
  end

  # The call preferences: the voice calls speak with and whether they speak
  # as the Router (docs/messaging-voice.md#call-preferences).
  put "/v1/comma/workspaces/:workspace_id/integrations/voice/preferences",
    private: %{workspace_capability: :voice} do
    with_voice_numbers(conn, workspace_id, fn workspace, _user ->
      Salix.Control.VoiceNumbers.set_preferences(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        voice_number_attrs(conn.body_params, ["voice", "router_calls"])
      )
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/integrations/voice/custom-voice",
    private: %{workspace_capability: :voice} do
    with_voice_numbers(conn, workspace_id, fn workspace, _user ->
      Salix.Control.VoiceNumbers.create_custom_voice(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        voice_number_attrs(conn.body_params, ["name", "description"])
      )
    end)
  end

  # A short spoken sample of a call voice, as base64 WAV.
  post "/v1/comma/workspaces/:workspace_id/integrations/voice/preview",
    private: %{workspace_capability: :voice} do
    with_workspace_voice(
      conn,
      workspace_id,
      200,
      fn workspace, _user ->
        Salix.Control.VoiceNumbers.preview(
          workspace["default_group_id"],
          workspace["salix_tenant_id"],
          voice_number_attrs(conn.body_params, ["voice", "language"])
        )
      end,
      fn %{"audio" => audio} ->
        %{"content_type" => "audio/wav", "audio" => Base.encode64(audio)}
      end
    )
  end

  # ---- Signal (docs/messaging-voice.md) ----
  #
  # The Signal chats connected to the workspace's default group. A connection
  # code is shown once; the user sends it on Signal to the workspace's Signal
  # number. The workspace may set its own number, overriding the platform one.
  get "/v1/comma/workspaces/:workspace_id/integrations/signal",
    private: %{workspace_capability: :personal_im} do
    with_workspace_signal(conn, workspace_id, fn workspace, _user ->
      Salix.Control.Signal.status(workspace["default_group_id"], workspace["salix_tenant_id"])
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/integrations/signal/claims",
    private: %{workspace_capability: :personal_im} do
    with_workspace_signal(conn, workspace_id, fn workspace, user ->
      Salix.Control.Signal.start_claim(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        "comma_user:" <> user["id"]
      )
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/integrations/signal/claims/:claim_id",
    private: %{workspace_capability: :personal_im} do
    with_workspace_signal(conn, workspace_id, fn workspace, _user ->
      Salix.Control.Signal.cancel_claim(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        claim_id
      )
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/integrations/signal/bindings/:binding_id",
    private: %{workspace_capability: :personal_im} do
    with_workspace_signal(conn, workspace_id, fn workspace, _user ->
      Salix.Control.Signal.remove_binding(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        binding_id
      )
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/integrations/signal/number",
    private: %{workspace_capability: :personal_im} do
    with_workspace_signal(conn, workspace_id, fn workspace, _user ->
      Salix.Control.Signal.tenant_number(workspace["salix_tenant_id"])
    end)
  end

  put "/v1/comma/workspaces/:workspace_id/integrations/signal/number",
    private: %{workspace_capability: :personal_im} do
    with_workspace_signal(conn, workspace_id, fn workspace, _user ->
      Salix.Control.Signal.put_tenant_number(workspace["salix_tenant_id"], %{
        "number" => signal_number_param(conn.body_params)
      })
    end)
  end

  # Settings › Tailscale: the workspace Group's node in the owner's own
  # tailnet (SalixAgent.Tailnet). The login link is in the status while the
  # node waits for a tailnet admin.
  get "/v1/comma/workspaces/:workspace_id/integrations/tailnet",
    private: %{workspace_capability: :workspace} do
    with_workspace_tailnet(conn, workspace_id, fn workspace, _user ->
      Salix.Control.Tailnet.status(workspace["default_group_id"], workspace["salix_tenant_id"])
    end)
  end

  put "/v1/comma/workspaces/:workspace_id/integrations/tailnet",
    private: %{workspace_capability: :workspace} do
    with_workspace_tailnet(conn, workspace_id, fn workspace, user ->
      Salix.Control.Tailnet.connect(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        conn.body_params || %{},
        "comma_user:" <> user["id"]
      )
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/integrations/tailnet",
    private: %{workspace_capability: :workspace} do
    with_workspace_tailnet(conn, workspace_id, fn workspace, user ->
      Salix.Control.Tailnet.disconnect(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        "comma_user:" <> user["id"]
      )
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/integrations/tailnet/peers",
    private: %{workspace_capability: :workspace} do
    cursor = parse_int(conn.query_params["cursor"], 0)

    with_workspace_tailnet(conn, workspace_id, fn workspace, _user ->
      Salix.Control.Tailnet.peers(
        workspace["default_group_id"],
        workspace["salix_tenant_id"],
        max(cursor, 0)
      )
    end)
  end

  post "/v1/comma/groups/:group_id/meeting-tasks" do
    with_user(conn, fn user, session ->
      case Comma.MeetingTasks.enter(user, session, group_id, conn.body_params || %{}) do
        {:ok, task} -> send_json(conn, 200, task)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/meeting-tasks/:occurrence_id" do
    with_user(conn, fn user, session ->
      case Comma.MeetingTasks.update(
             user,
             session,
             group_id,
             occurrence_id,
             conn.body_params || %{}
           ) do
        {:ok, task} -> send_json(conn, 200, task)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/personal-meetings/join" do
    with_user(conn, fn user, session ->
      case Comma.PersonalMeetings.join(user, session, group_id, conn.body_params || %{}) do
        {:ok, meeting} -> send_json(conn, 200, meeting)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/personal-meetings/:meeting_id/leave" do
    with_user(conn, fn user, session ->
      case Comma.PersonalMeetings.leave(user, session, group_id, meeting_id) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/personal-meetings" do
    with_user(conn, fn user, session ->
      limit = parse_int(conn.query_params["limit"], 25)
      status = conn.query_params["status"] || "all"

      case Comma.PersonalMeetings.list(user, session, group_id, limit: limit, status: status) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/personal-meetings/settings" do
    with_user(conn, fn user, session ->
      case Comma.PersonalMeetings.get_settings(user, session, group_id) do
        {:ok, settings} -> send_json(conn, 200, settings)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/groups/:group_id/personal-meetings/settings" do
    with_user(conn, fn user, session ->
      case Comma.PersonalMeetings.update_settings(
             user,
             session,
             group_id,
             conn.body_params || %{}
           ) do
        {:ok, settings} -> send_json(conn, 200, settings)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/upcoming-meetings" do
    with_user(conn, fn user, session ->
      limit = parse_int(conn.query_params["limit"], 20)

      case CommaWeb.UpcomingMeetings.list(user, session, group_id, limit: limit) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/local-file-refs",
    private: %{workspace_capability: :local_computers} do
    with_user(conn, fn user, session ->
      case register_workspace_local_file_ref(
             conn,
             user,
             session,
             workspace_id,
             conn.body_params || %{}
           ) do
        {:ok, ref} -> send_json(conn, 201, ref)
        {:error, reason} -> local_file_ref_error(conn, reason, workspace_id)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/compute", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case compute_page_options(conn.query_params) do
        {:ok, options} ->
          case Comma.Compute.get(user, session, workspace_id, options) do
            {:ok, result} -> send_json(conn, 200, result)
            {:error, reason} -> compute_error(conn, reason)
          end

        {:error, reason} ->
          compute_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/compute/requests/:request_id",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.Compute.get_creation(user, session, workspace_id, request_id) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute/environments", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.Compute.create_environment(user, session, workspace_id, conn.body_params || %{}) do
        {:ok, result} -> send_json(conn, 201, result)
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute/workloads", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.Compute.create_workload(user, session, workspace_id, conn.body_params || %{}) do
        {:ok, result} -> send_json(conn, 201, result)
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/compute/workloads/:workload_id",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.Compute.get_workload(user, session, workspace_id, workload_id) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  patch "/v1/comma/workspaces/:workspace_id/compute/workloads/:workload_id",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.Compute.rename_workload(
             user,
             session,
             workspace_id,
             workload_id,
             conn.body_params || %{}
           ) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute/workloads/:workload_id/retry",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.Compute.retry_workload(
             user,
             session,
             workspace_id,
             workload_id,
             conn.body_params || %{}
           ) do
        {:ok, result} -> send_json(conn, 202, result)
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute/workloads/:workload_id/deletion",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.Compute.delete_workload(
             user,
             session,
             workspace_id,
             workload_id,
             conn.body_params || %{}
           ) do
        {:ok, result} -> send_json(conn, 202, result)
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute/grants", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.Compute.issue_grant(user, session, workspace_id, conn.body_params || %{}) do
        {:ok, result} -> send_json(conn, 201, result)
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute-nodes/agent-vmm/install-commands",
    workspace_policy: :operation do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with_user(conn, fn user, session ->
      request_id = conn |> get_req_header("idempotency-key") |> List.first()
      base_url = SystemsRuntime.get_env(:salix_web, :public_base_url) || request_url(conn)

      with {:ok, base_url} <- SalixStore.AgentVMMRegistrations.Headless.delivery(base_url),
           {:ok, descriptor} <-
             Comma.Compute.request_agent_vmm_headless_install(user, session, workspace_id, %{
               "request_id" => request_id
             }),
           {:ok, command} <-
             SalixStore.AgentVMMRegistrations.Headless.command(descriptor, base_url) do
        send_json(conn, 200, command)
      else
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute-nodes/agent-vmm/registrations",
    workspace_policy: :operation do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with_user(conn, fn user, session ->
      request_id = conn |> get_req_header("idempotency-key") |> List.first()
      attrs = Map.put(conn.body_params || %{}, "request_id", request_id)

      case Comma.Compute.request_agent_vmm_install(user, session, workspace_id, attrs) do
        {:ok, descriptor} ->
          send_json(conn, 200, %{
            "registration" => descriptor.registration,
            "descriptor" => install_descriptor(conn, descriptor)
          })

        {:error, reason} ->
          compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute-nodes/agent-vmm/local-mappings",
    workspace_policy: :operation do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with_user(conn, fn user, session ->
      case Comma.Compute.local_mappings(user, session, workspace_id, conn.body_params["targets"]) do
        {:ok, mappings} -> send_json(conn, 200, %{"mappings" => mappings})
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute-nodes/agent-vmm/local-workloads",
    workspace_policy: :operation do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with_user(conn, fn user, session ->
      case Comma.Compute.local_workloads(
             user,
             session,
             workspace_id,
             conn.body_params["target"],
             conn.body_params["after_id"] || ""
           ) do
        {:ok, page} -> send_json(conn, 200, page)
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute-nodes/agent-vmm/recovery/candidates",
    workspace_policy: :operation do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with_user(conn, fn user, session ->
      case Comma.Compute.agent_vmm_recovery_candidates(
             user,
             session,
             workspace_id,
             conn.body_params["registration_ids"]
           ) do
        {:ok, candidates} -> send_json(conn, 200, %{"candidates" => candidates})
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute-nodes/agent-vmm/registrations/:registration_id/recovery/challenge",
    workspace_policy: :operation do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with_user(conn, fn user, session ->
      case Comma.Compute.agent_vmm_recovery_challenge(
             user,
             session,
             workspace_id,
             registration_id,
             conn.body_params["candidate_credential_hash"]
           ) do
        {:ok, recovery} -> send_json(conn, 200, recovery)
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute-nodes/agent-vmm/registrations/requests/:request_id/cancel",
    workspace_policy: :operation do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with_user(conn, fn user, session ->
      case Comma.Compute.cancel_agent_vmm_request(user, session, workspace_id, request_id) do
        {:ok, registration} -> send_json(conn, 200, %{registration: registration})
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/compute-nodes/agent-vmm/registrations/requests/:request_id",
    workspace_policy: :operation do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with_user(conn, fn user, session ->
      case Comma.Compute.get_agent_vmm_request(
             user,
             session,
             workspace_id,
             request_id
           ) do
        {:ok, operation} ->
          send_json(conn, 200, %{
            "registration" => operation
          })

        {:error, reason} ->
          compute_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/compute-nodes/agent-vmm/registrations/:registration_id",
    workspace_policy: :operation do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with_user(conn, fn user, session ->
      case Comma.Compute.observe_agent_vmm_install(user, session, workspace_id, registration_id) do
        {:ok, operation} -> send_json(conn, 200, %{"registration" => operation})
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute-nodes/agent-vmm/registrations/:registration_id/retry",
    workspace_policy: :operation do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with_user(conn, fn user, session ->
      case Comma.Compute.retry_agent_vmm_install(user, session, workspace_id, registration_id) do
        {:ok, descriptor} ->
          send_json(conn, 200, %{
            "registration" => descriptor.registration,
            "descriptor" => install_descriptor(conn, descriptor)
          })

        {:error, reason} ->
          compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute-nodes/agent-vmm/registrations/:registration_id/revoke",
    workspace_policy: :operation do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with_user(conn, fn user, session ->
      case Comma.Compute.revoke_agent_vmm_install(user, session, workspace_id, registration_id) do
        {:ok, operation} -> send_json(conn, 200, %{"registration" => operation})
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute-nodes/agent-vmm/registrations/:registration_id/enable",
    workspace_policy: :operation do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with_user(conn, fn user, session ->
      case Comma.Compute.configure_agent_vmm_install(
             user,
             session,
             workspace_id,
             registration_id,
             true
           ) do
        {:ok, operation} -> send_json(conn, 200, %{"registration" => operation})
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute-nodes/agent-vmm/registrations/:registration_id/initialize-workload",
    workspace_policy: :operation do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with_user(conn, fn user, session ->
      case Comma.Compute.initialize_agent_vmm_workload(
             user,
             session,
             workspace_id,
             registration_id
           ) do
        {:ok, operation} -> send_json(conn, 200, %{"registration" => operation})
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute-nodes/agent-vmm/registrations/:registration_id/disable",
    workspace_policy: :operation do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with_user(conn, fn user, session ->
      case Comma.Compute.configure_agent_vmm_install(
             user,
             session,
             workspace_id,
             registration_id,
             false
           ) do
        {:ok, operation} -> send_json(conn, 200, %{"registration" => operation})
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute-nodes/agent-vmm/registrations/:registration_id/recovery",
    workspace_policy: :operation do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with_user(conn, fn user, session ->
      case Comma.Compute.replace_agent_vmm_credential(
             user,
             session,
             workspace_id,
             registration_id,
             conn.body_params["proof"],
             conn.body_params["candidate_credential"]
           ) do
        {:ok, registration} ->
          case SalixStore.AgentVMMConnectionConfig.issue(%{
                 id: registration.id,
                 environment_id: registration.environment_id
               }) do
            {:ok, config} -> send_json(conn, 200, Map.put(config, :registration, registration))
            {:error, reason} -> compute_error(conn, reason)
          end

        {:error, reason} ->
          compute_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/workspaces/:workspace_id/compute/environments/:environment_id/retention",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.Compute.retain(
             user,
             session,
             workspace_id,
             environment_id,
             conn.body_params || %{}
           ) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute/environments/:environment_id/drain",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.Compute.drain(
             user,
             session,
             workspace_id,
             environment_id,
             conn.body_params || %{}
           ) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/compute/environments/:environment_id/revoke",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      case Comma.Compute.revoke(
             user,
             session,
             workspace_id,
             environment_id,
             conn.body_params || %{}
           ) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> compute_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/proactive/slack-channel" do
    with_user(conn, &CommaWeb.ProactiveTrEndpoints.slack_channel(conn, &1, &2))
  end

  # Proactive file recommendation ranking for any signed-in Workspace member.
  post "/v1/comma/proactive/file-decide" do
    with_user(conn, fn user, session ->
      CommaWeb.ProactiveFileDecideEndpoints.decide(conn, user, session)
    end)
  end

  # Desktop T/R proposals of a personal Workspace's sole member
  # (`CommaWeb.ProactiveTrEndpoints`).
  post "/v1/comma/proactive/anchor-trigger" do
    with_user(conn, &CommaWeb.ProactiveTrEndpoints.trigger(conn, &1, &2))
  end

  post "/v1/comma/proactive/proposals/claim" do
    with_user(conn, &CommaWeb.ProactiveTrEndpoints.claim(conn, &1, &2))
  end

  post "/v1/comma/proactive/proposals/:key/apply" do
    with_user(conn, &CommaWeb.ProactiveTrEndpoints.apply(conn, &1, &2, key))
  end

  post "/v1/comma/proactive/proposals/:key/dismiss" do
    with_user(conn, &CommaWeb.ProactiveTrEndpoints.dismiss(conn, &1, &2, key))
  end

  get "/v1/comma/proactive/drafts" do
    with_user(conn, &CommaWeb.ProactiveTrEndpoints.list_drafts(conn, &1, &2))
  end

  get "/v1/comma/proactive/drafts/:id/preview" do
    with_user(conn, &CommaWeb.ProactiveTrEndpoints.preview(conn, &1, &2, id))
  end

  get "/v1/comma/proactive/drafts/:id/stream" do
    with_user(conn, &CommaWeb.ProactiveTrEndpoints.stream_draft(conn, &1, &2, id))
  end

  post "/v1/comma/proactive/drafts/:id/steer" do
    with_user(conn, &CommaWeb.ProactiveTrEndpoints.steer_draft(conn, &1, &2, id))
  end

  get "/v1/comma/proactive/events" do
    with_user(conn, &CommaWeb.ProactiveTrEndpoints.events(conn, &1, &2))
  end

  post "/v1/comma/proactive/scopes/mute" do
    with_user(conn, &CommaWeb.ProactiveTrEndpoints.mute_scope(conn, &1, &2))
  end

  post "/v1/comma/proactive/drafts/:id/discard" do
    with_user(conn, &CommaWeb.ProactiveTrEndpoints.discard(conn, &1, &2, id))
  end

  post "/v1/comma/proactive/drafts/:id/undo-discard" do
    with_user(conn, &CommaWeb.ProactiveTrEndpoints.undo_discard(conn, &1, &2, id))
  end

  # The owner's automatic proactive messages, shown in Routine settings.
  get "/v1/comma/groups/:group_id/proactive" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, result} <- CommaWeb.Proactive.settings(user, session, group_id) do
        send_json(conn, 200, result)
      else
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/groups/:group_id/proactive" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, result} <-
             CommaWeb.Proactive.configure(user, session, group_id, conn.body_params || %{}) do
        send_json(conn, 200, result)
      else
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/assistant-chat" do
    ensure_group_chat(conn, group_id)
  end

  defp ensure_group_chat(conn, group_id) do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, conversation} <-
             Comma.AssistantChats.ensure_chat(
               user,
               session,
               group_id,
               conversation_transcript_options(conn)
             ) do
        # Home entry starts the owner's source collection chain off the request
        # path. A later entry restarts a chain that stopped.
        case CommaWeb.MemberSourceIngest.enqueue(user, session, group_id) do
          :ok -> :ok
          {:error, _} -> Logger.warning("member source collection could not be queued")
        end

        send_json(conn, 200, conversation)
      else
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/skills", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, skills} <- Comma.Skills.list(user, session, workspace_id) do
        send_json(conn, 200, %{"data" => skills})
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/skills/:skill_id/file", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           path when is_binary(path) <- conn.query_params["path"],
           {:ok, file} <- Comma.Skills.read_file(user, session, workspace_id, skill_id, path) do
        send_json(conn, 200, file)
      else
        nil -> comma_error(conn, :not_found)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/skills/:skill_id", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, skill} <- Comma.Skills.get(user, session, workspace_id, skill_id) do
        send_json(conn, 200, skill)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/plugins", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           :ok <-
             CommaWeb.PluginConnections.maybe_reconcile_workspace_colab(
               user,
               session,
               workspace_id
             ),
           {:ok, plugins} <-
             Comma.Plugins.list(user, session, workspace_id,
               client: client_capabilities(conn),
               locale: Comma.Locale.resolve(user, conn)
             ) do
        send_json(conn, 200, %{"data" => plugins})
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/mcp-servers", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, servers} <- CommaWeb.McpServers.list(user, session, workspace_id) do
        send_json(conn, 200, servers)
      else
        {:error, reason} -> mcp_servers_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/mcp-servers", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, servers} <-
             CommaWeb.McpServers.add(user, session, workspace_id, conn.body_params) do
        send_json(conn, 200, servers)
      else
        {:error, reason} -> mcp_servers_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/mcp-servers/:server_id/connect",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, servers} <-
             CommaWeb.McpServers.connect(user, session, workspace_id, server_id) do
        send_json(conn, 200, servers)
      else
        {:error, reason} -> mcp_servers_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/mcp-servers/:server_id",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, servers} <- CommaWeb.McpServers.remove(user, session, workspace_id, server_id) do
        send_json(conn, 200, servers)
      else
        {:error, reason} -> mcp_servers_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/mcp-servers/:mcp_id/bind",
    workspace_policy: :operation do
    workspace_mcp_write(conn, fn user, session ->
      CommaWeb.McpServers.bind(user, session, workspace_id, mcp_id)
    end)
  end

  patch "/v1/comma/workspaces/:workspace_id/mcp-servers/:mcp_id/definition",
    workspace_policy: :operation do
    workspace_mcp_write(conn, fn user, session ->
      CommaWeb.McpServers.update_definition(user, session, workspace_id, mcp_id, conn.body_params)
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/mcp-servers/:mcp_id/definition",
    workspace_policy: :operation do
    workspace_mcp_write(conn, fn user, session ->
      CommaWeb.McpServers.delete_definition(user, session, workspace_id, mcp_id)
    end)
  end

  put "/v1/comma/workspaces/:workspace_id/onboarding/computer-context",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, result} <-
             Comma.OnboardingTasks.report_computer_context(
               user,
               session,
               workspace_id,
               conn.body_params || %{}
             ) do
        send_json(conn, 200, result)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/onboarding/tasks",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      conn = Plug.Conn.fetch_query_params(conn)

      with :ok <- full_workspace_session(session),
           {:ok, result} <-
             Comma.OnboardingTasks.list_tasks(
               user,
               session,
               workspace_id,
               locale: conn.query_params["locale"]
             ) do
        send_json(conn, 200, result)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/plugins/slack/channels", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      conn = Plug.Conn.fetch_query_params(conn)

      with :ok <- full_workspace_session(session),
           {:ok, page} <-
             CommaWeb.SlackDirectory.channels(
               user,
               session,
               workspace_id,
               conn.query_params["cursor"]
             ) do
        send_json(conn, 200, page)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/plugins/slack/channels/:channel_id/members",
    workspace_policy: :operation do
    with_user(conn, fn user, session ->
      conn = Plug.Conn.fetch_query_params(conn)

      with :ok <- full_workspace_session(session),
           {:ok, page} <-
             CommaWeb.SlackDirectory.channel_members(
               user,
               session,
               workspace_id,
               channel_id,
               conn.query_params["cursor"]
             ) do
        send_json(conn, 200, page)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/plugins/slack/people", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      conn = Plug.Conn.fetch_query_params(conn)

      with :ok <- full_workspace_session(session),
           {:ok, page} <-
             CommaWeb.SlackDirectory.people(
               user,
               session,
               workspace_id,
               conn.query_params["cursor"]
             ) do
        send_json(conn, 200, page)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  # Rolling-upgrade compatibility for clients that predate unified Install.
  # The current Comma client does not expose connection as a product action.
  get "/v1/comma/workspaces/:workspace_id/plugins/:plugin_id/connection",
    workspace_policy: :operation do
    with_plugin_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, status} <-
             CommaWeb.PluginConnections.get(user, session, workspace_id, plugin_id) do
        send_json(conn, 200, status)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/plugins/:plugin_id/personal-sources",
    workspace_policy: :operation do
    with_plugin_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, sources} <-
             CommaWeb.PluginConnections.personal_sources(user, session, workspace_id, plugin_id) do
        send_json(conn, 200, sources)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/plugins/:plugin_id/tool-groups",
    workspace_policy: :operation do
    with_plugin_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, groups} <-
             CommaWeb.PluginConnections.tool_groups(user, session, workspace_id, plugin_id) do
        send_json(conn, 200, groups)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/plugins/:plugin_id/stillfail-stations" do
    with_plugin_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, stations} <-
             CommaWeb.PluginConnections.stillfail_stations(user, session, workspace_id, plugin_id) do
        send_json(conn, 200, stations)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/plugins/:plugin_id/stillfail-stations/:device_id" do
    with_plugin_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, stations} <-
             CommaWeb.PluginConnections.disconnect_stillfail_station(
               user,
               session,
               workspace_id,
               plugin_id,
               device_id
             ) do
        send_json(conn, 200, stations)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/workspaces/:workspace_id/plugins/:plugin_id/tool-groups/:tool_group",
    workspace_policy: :operation do
    with_plugin_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, groups} <-
             CommaWeb.PluginConnections.set_tool_group(
               user,
               session,
               workspace_id,
               plugin_id,
               tool_group,
               conn.body_params["enabled"]
             ) do
        send_json(conn, 200, groups)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/plugins/:plugin_id/personal-sources/prepare",
    workspace_policy: :operation do
    with_plugin_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, confirmation} <-
             CommaWeb.PluginConnections.prepare_existing(
               user,
               session,
               workspace_id,
               plugin_id,
               conn.body_params["toolkit"],
               conn.body_params["connection_id"],
               conn.body_params || %{}
             ) do
        send_json(conn, 200, confirmation)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/plugins/:plugin_id/personal-sources/accounts/:account_id",
    workspace_policy: :operation do
    with_plugin_user(conn, fn user, session ->
      opts =
        Map.merge(
          if(is_map(conn.query_params), do: conn.query_params, else: %{}),
          if(is_map(conn.body_params), do: conn.body_params, else: %{})
        )

      with :ok <- full_workspace_session(session),
           {:ok, result} <-
             CommaWeb.PluginConnections.remove_personal_source_account(
               user,
               session,
               workspace_id,
               plugin_id,
               account_id,
               opts
             ) do
        send_json(conn, 200, result)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/plugins/:plugin_id/personal-sources/confirm",
    workspace_policy: :operation do
    with_plugin_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, confirmed} <-
             CommaWeb.PluginConnections.confirm_existing(
               user,
               session,
               workspace_id,
               plugin_id,
               conn.body_params["state"]
             ) do
        send_json(conn, 200, confirmed)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/plugins/:plugin_id/reauthorize",
    workspace_policy: :operation do
    with_plugin_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, result} <-
             CommaWeb.PluginConnections.reauthorize(
               user,
               session,
               workspace_id,
               plugin_id,
               conn.body_params || %{}
             ) do
        send_json(conn, 200, result)
      else
        {:error, {:precondition_failed, message}} ->
          send_json(conn, 412, %{error: message})

        {:error, {:internal, _message}} ->
          send_error(conn, 503, :plugins_unavailable)

        {:error, reason} ->
          comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/plugins/:plugin_id/personal-sources/cancel",
    workspace_policy: :operation do
    with_plugin_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, :ok} <-
             CommaWeb.PluginConnections.cancel_operation(
               user,
               session,
               workspace_id,
               plugin_id,
               conn.body_params["state"]
             ) do
        send_json(conn, 200, %{"cancelled" => true})
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/plugins/:plugin_id/authorize",
    workspace_policy: :operation do
    with_plugin_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, authorization} <-
             CommaWeb.PluginConnections.authorize_legacy(
               user,
               session,
               workspace_id,
               plugin_id
             ) do
        send_json(conn, 200, authorization)
      else
        {:error, {:precondition_failed, message}} ->
          send_json(conn, 412, %{error: message})

        {:error, {:internal, _message}} ->
          send_error(conn, 503, :plugins_unavailable)

        {:error, reason} ->
          comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/recommendations",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           :ok <- adopt_client_locale(user, conn.query_params["locale"]),
           {:ok, recommendations} <-
             CommaWeb.RecommendationRuntime.ensure(
               user,
               session,
               workspace,
               conn.query_params["timezone"],
               exposure: true
             ) do
        send_json(conn, 200, recommendations)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  patch "/v1/comma/workspaces/:workspace_id/recommendations/settings",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, _recommendations} <-
             CommaWeb.RecommendationRuntime.ensure(user, session, workspace),
           {:ok, recommendations} <-
             Comma.Recommendations.update_settings(
               user,
               session,
               workspace_id,
               conn.body_params || %{}
             ),
           {:ok, _profile} <- CommaWeb.RecommendationRuntime.reconcile(user, session, workspace) do
        send_json(conn, 200, recommendations)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/recommendations/link-preview",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, preview} <-
             CommaWeb.RecommendationLinkPreview.preview_connected(
               workspace,
               conn.query_params["href"],
               conn.query_params["sourceId"],
               user["id"]
             ) do
        send_json(conn, 200, preview)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  # The avatar of a person on a link preview card or of a GitHub repository
  # owner, by the reference this server signed (CommaWeb.LinkPreviewAvatar).
  get "/v1/comma/link-preview-avatars/:ref" do
    with_user(conn, fn _user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, media_type, body} <- CommaWeb.LinkPreviewAvatar.fetch(ref) do
        conn
        |> put_resp_header("cache-control", "private, max-age=86400")
        |> put_resp_header("content-type", media_type)
        |> put_resp_header("x-content-type-options", "nosniff")
        |> send_resp(200, body)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  # Short-lived signed CAS avatar/media for Intelligent UI cards.
  get "/v1/comma/cas/ui/:token" do
    with_user(conn, fn _user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, media_type, body, remaining_ttl} <-
             SalixStore.IntelligentUI.MediaCAS.fetch_signed_token(token) do
        conn
        |> put_resp_header("cache-control", "private, max-age=#{remaining_ttl}")
        |> put_resp_header("content-type", media_type)
        |> put_resp_header("content-security-policy", "default-src 'none'; sandbox")
        |> put_resp_header("x-content-type-options", "nosniff")
        |> send_resp(200, body)
      else
        {:error, reason}
        when reason in [:invalid_signature, :expired, :invalid_asset, :not_found] ->
          comma_error(conn, :not_found)

        {:error, reason} when reason in [:signing_not_configured, :service_unavailable] ->
          comma_error(conn, {:unavailable, :media_cas_unavailable})

        {:error, {:storage_error, _reason}} ->
          comma_error(conn, {:unavailable, :media_cas_unavailable})

        {:error, reason} ->
          comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/recommendations/refresh",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           :ok <- CommaWeb.RecommendationRuntime.prepare_refresh(user, session, workspace),
           {:ok, result} <-
             Comma.Recommendations.request_refresh(user, session, workspace_id, "manual") do
        send_json(conn, 202, result)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  # The member does not want to hear about one Routine source item again.
  post "/v1/comma/workspaces/:workspace_id/recommendations/dismissals",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      body = conn.body_params || %{}

      reason = if body["reason"] == "handled", do: "handled", else: "dismissed"

      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, envelope} <-
             Comma.Recommendations.dismiss(
               user,
               session,
               workspace_id,
               body["sourceId"],
               body["sourceUrl"],
               reason: reason
             ) do
        send_json(conn, 200, CommaWeb.ProactiveRoutine.project(envelope, workspace))
      else
        {:error, :invalid_recommendation_dismissal} ->
          comma_error(conn, {:bad_request, "invalid_recommendation_dismissal"})

        {:error, reason} ->
          comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/home/layout",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id) do
        CommaWeb.HomeLayoutEndpoints.get_layout(conn, workspace, user)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/home/events",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id) do
        CommaWeb.HomeLayoutEndpoints.events(conn, user, session, workspace)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/home/spaces/reorder",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id) do
        CommaWeb.HomeLayoutEndpoints.reorder_spaces(conn, workspace, conn.body_params)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/home/spaces",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id) do
        CommaWeb.HomeLayoutEndpoints.create_space(conn, workspace, conn.body_params)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  patch "/v1/comma/workspaces/:workspace_id/home/spaces/:space_id",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id) do
        CommaWeb.HomeLayoutEndpoints.update_space(conn, workspace, space_id, conn.body_params)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/home/spaces/:space_id",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id) do
        CommaWeb.HomeLayoutEndpoints.delete_space(conn, workspace, space_id)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/home/widgets/reorder",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id) do
        CommaWeb.HomeLayoutEndpoints.reorder_widgets(conn, workspace, conn.body_params, user)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/home/widgets",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id) do
        CommaWeb.HomeLayoutEndpoints.create_widget(conn, workspace, conn.body_params)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  patch "/v1/comma/workspaces/:workspace_id/home/widgets/:widget_id",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id) do
        CommaWeb.HomeLayoutEndpoints.update_widget(
          conn,
          workspace,
          widget_id,
          conn.body_params,
          user
        )
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/workspaces/:workspace_id/home/widgets/:widget_id/records",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id) do
        CommaWeb.HomeLayoutEndpoints.upsert_widget_records(
          conn,
          user,
          workspace,
          widget_id,
          conn.body_params
        )
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/home/widgets/:widget_id",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id) do
        CommaWeb.HomeLayoutEndpoints.delete_widget(conn, workspace, widget_id)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/home/widgets/:widget_id/refresh",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with :ok <- Comma.HomeSpaces.Availability.check(user),
           :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id) do
        CommaWeb.HomeLayoutEndpoints.refresh_widget(conn, user, workspace, widget_id)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/plugins/:plugin_id/install" do
    with_plugin_user(conn, fn user, session ->
      install =
        cond do
          conn.body_params["contract"] == "unified_v1" ->
            fn user, session, workspace_id, plugin_id ->
              CommaWeb.PluginConnections.install(
                user,
                session,
                workspace_id,
                plugin_id,
                conn.body_params
              )
            end

          plugin_id == "google-colab" ->
            fn user, session, workspace_id, _plugin_id ->
              CommaWeb.PluginConnections.install_legacy_colab(user, session, workspace_id)
            end

          true ->
            &Comma.Plugins.install/4
        end

      with :ok <- full_workspace_session(session),
           :ok <-
             Comma.Plugins.offered(
               user,
               session,
               workspace_id,
               plugin_id,
               client_capabilities(conn)
             ),
           {:ok, result} <- install.(user, session, workspace_id, plugin_id) do
        send_json(conn, 200, result)
      else
        {:error, {:precondition_failed, message}} ->
          send_json(conn, 412, %{error: message})

        {:error, :too_many_stillfail_stations} ->
          send_error(conn, 409, :too_many_stillfail_stations)

        {:error, {:internal, _message}} ->
          send_error(conn, 503, :plugins_unavailable)

        {:error, reason} ->
          comma_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/workspaces/:workspace_id/plugins/:plugin_id", workspace_policy: :operation do
    with_plugin_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, plugin} <-
             CommaWeb.PluginConnections.uninstall(user, session, workspace_id, plugin_id) do
        send_json(conn, 200, plugin)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  forward("/v1/comma/workspaces/:workspace_id/plugins/app-store-connect",
    to: CommaWeb.AppStoreConnectRouter
  )

  get "/v1/comma/groups/:group_id/whiteboards" do
    CommaWeb.Whiteboards.list(conn, group_id)
  end

  get "/v1/comma/groups/:group_id/whiteboards/:board_id" do
    CommaWeb.Whiteboards.show(conn, group_id, board_id)
  end

  put "/v1/comma/groups/:group_id/whiteboards/:board_id" do
    CommaWeb.Whiteboards.put(conn, group_id, board_id)
  end

  delete "/v1/comma/groups/:group_id/whiteboards/:board_id" do
    CommaWeb.Whiteboards.delete(conn, group_id, board_id)
  end

  post "/v1/comma/groups/:group_id/whiteboards/:board_id/realtime-ticket" do
    CommaWeb.Whiteboards.realtime_ticket(conn, group_id, board_id)
  end

  get "/v1/comma/whiteboards/:group_id/:board_id/avatars/:user_id/:avatar_id" do
    CommaWeb.Whiteboards.avatar(conn, group_id, board_id, user_id, avatar_id)
  end

  post "/v1/comma/groups/:group_id/files" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, group_scope} <- Comma.Workspaces.authorize_group(user, session, group_id),
           {:ok, upload} <- extract_upload(conn.body_params || %{}),
           {:ok, file} <- Comma.GroupFiles.store(group_scope, upload.filename, upload.binary) do
        send_json(conn, 201, file)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  # A composer attachment of any type, its bytes the raw body, stored as they
  # arrive (`Comma.GroupFiles.store_stream/4`): `?name=` names it and `?size=`
  # is its length in bytes.
  put "/v1/comma/groups/:group_id/files" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, group_scope} <- Comma.Workspaces.authorize_group(user, session, group_id),
           {:ok, name, size} <- stream_upload_head(conn) do
        key = {__MODULE__, :upload_conn, SystemsRuntime.Proc.make_ref()}
        Process.put(key, conn)
        result = Comma.GroupFiles.store_stream(group_scope, name, size, upload_body(key))
        conn = Process.delete(key)

        case result do
          {:ok, file} -> send_json(conn, 201, file)
          {:error, reason} -> comma_error(conn, reason)
        end
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  # A composer attachment sent in parts (`Comma.GroupFiles.begin_upload/2`):
  # JSON `{"size"}` begins it, each part is a request of its own, and JSON
  # `{"name", "etags"}` completes it, so no request carries more than a part.
  post "/v1/comma/groups/:group_id/uploads" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, group_scope} <- Comma.Workspaces.authorize_group(user, session, group_id),
           {:ok, upload} <- Comma.GroupFiles.begin_upload(group_scope, conn.body_params["size"]) do
        send_json(conn, 201, upload)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  # Part `number` (from 1) of an upload, its bytes the raw body.
  put "/v1/comma/groups/:group_id/uploads/:upload_id/parts/:number" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, group_scope} <- Comma.Workspaces.authorize_group(user, session, group_id),
           {number, ""} when number > 0 <- Integer.parse(number),
           {:ok, body, conn} <- read_upload_part(conn) do
        case Comma.GroupFiles.put_upload_part(group_scope, upload_id, number, body) do
          {:ok, part} -> send_json(conn, 200, part)
          {:error, reason} -> comma_error(conn, reason)
        end
      else
        {:error, reason} -> comma_error(conn, reason)
        _invalid -> comma_error(conn, :file_required)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/uploads/:upload_id/complete" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, group_scope} <- Comma.Workspaces.authorize_group(user, session, group_id),
           %{"name" => name, "etags" => etags} when is_binary(name) and is_list(etags) <-
             conn.body_params,
           {:ok, file} <- Comma.GroupFiles.finish_upload(group_scope, upload_id, name, etags) do
        send_json(conn, 201, file)
      else
        {:error, reason} -> comma_error(conn, reason)
        _invalid -> comma_error(conn, :file_required)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/files" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, group_scope} <- Comma.Workspaces.authorize_group(user, session, group_id) do
        case Comma.GroupFiles.fetch_image(group_scope, conn.query_params["path"]) do
          {:ok, content_type, body} ->
            conn
            |> put_resp_header("cache-control", "private, no-store")
            |> put_resp_header("content-type", content_type)
            |> put_resp_header("x-content-type-options", "nosniff")
            |> send_resp(200, body)

          {:error, reason} ->
            group_file_read_error(conn, reason)
        end
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  # A file the composer uploaded (`/uploads/<name>`), of any type and size:
  # whole or the byte range a `Range` header names, as a message attachment is.
  get "/v1/comma/groups/:group_id/uploads/:name" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, group_scope} <- Comma.Workspaces.authorize_group(user, session, group_id) do
        with {:ok, upload} <- Comma.GroupFiles.open_upload(group_scope, name),
             {:ok, conn} <-
               conn
               |> put_resp_header("cache-control", "private, no-store")
               |> CommaWeb.AttachmentDownload.send(upload) do
          conn
        else
          {:error, reason} -> group_file_read_error(conn, reason)
        end
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  # Its media URL, as an attachment's (`…/attachments/:index/media`).
  post "/v1/comma/groups/:group_id/uploads/:name/media" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, group_scope} <- Comma.Workspaces.authorize_group(user, session, group_id) do
        ttl = Comma.ConversationAttachments.media_ttl_seconds()

        with {:ok, upload} <- Comma.GroupFiles.open_upload(group_scope, name),
             {:ok, url} <- Comma.ConversationAttachments.presign(upload, ttl) do
          send_json(conn, 200, %{
            "url" => url,
            "expires_at" => SystemsClock.system_time(:second) + ttl
          })
        else
          {:error, reason} -> group_file_read_error(conn, reason)
        end
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  # Hosted Drive access: for active Team Workspaces this serves the live
  # Organization Drive (readable and writable); for personal Workspaces without
  # a Synchronicity node it reads the hosted replica through the Drive binding.
  get "/v1/comma/groups/:group_id/drive/tree" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, _group_scope} <- Comma.Workspaces.authorize_group(user, session, group_id) do
        case CommaWeb.TeamOrganizationDriveAccess.authorize_user_group(user["id"], group_id) do
          {:ok, tenant} ->
            case CommaWeb.OrganizationDriveBrowse.tree(tenant,
                   cursor: conn.query_params["cursor"]
                 ) do
              {:ok, tree} ->
                conn
                |> put_resp_header("cache-control", "private, no-store")
                |> send_json(200, tree)

              {:error, reason} ->
                drive_error(conn, reason)
            end

          {:error, reason} ->
            comma_error(conn, reason)

          :not_team ->
            case CommaWeb.DriveBrowse.tree(group_id) do
              {:ok, tree} ->
                conn
                |> put_resp_header("cache-control", "private, no-store")
                |> send_json(200, tree)

              {:error, :not_configured} ->
                _ = Comma.Synchronicity.ensure_enqueued_for_group(group_id)
                drive_error(conn, :not_configured)

              {:error, reason} ->
                drive_error(conn, reason)
            end
        end
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/drive/file" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, _group_scope} <- Comma.Workspaces.authorize_group(user, session, group_id) do
        case CommaWeb.TeamOrganizationDriveAccess.authorize_user_group(user["id"], group_id) do
          {:ok, tenant} ->
            case CommaWeb.OrganizationDriveBrowse.open_file(tenant, conn.query_params["path"]) do
              {:ok, stream, _size} -> send_drive_file(conn, stream)
              {:error, reason} -> drive_error(conn, reason)
            end

          {:error, reason} ->
            comma_error(conn, reason)

          :not_team ->
            case CommaWeb.DriveBrowse.open_file(group_id, conn.query_params["path"]) do
              {:ok, stream, _size} ->
                send_drive_file(conn, stream)

              {:error, :not_configured} ->
                _ = Comma.Synchronicity.ensure_enqueued_for_group(group_id)
                drive_error(conn, :not_configured)

              {:error, reason} ->
                drive_error(conn, reason)
            end
        end
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/groups/:group_id/drive/file" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, _group_scope} <- Comma.Workspaces.authorize_group(user, session, group_id) do
        key = {__MODULE__, :org_drive_upload_conn}
        Process.put(key, conn)

        try do
          result =
            CommaWeb.OrganizationDriveBrowse.write_file(
              user["id"],
              group_id,
              conn.query_params["path"],
              org_drive_upload_body(key),
              expected_etag: conn.query_params["expected_etag"]
            )

          conn = Process.get(key)

          case result do
            {:ok, file} ->
              conn
              |> put_resp_header("cache-control", "private, no-store")
              |> send_json(200, file)

            :not_team ->
              send_error(conn, 403, :forbidden)

            {:error, :changed} ->
              send_error(conn, 409, :changed)

            {:error, reason} when reason in [:file_too_large, :upload_incomplete, :forbidden] ->
              comma_error(conn, reason)

            {:error, reason} ->
              drive_error(conn, reason)
          end
        after
          Process.delete(key)
        end
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/groups/:group_id/drive/file" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, _group_scope} <- Comma.Workspaces.authorize_group(user, session, group_id) do
        case CommaWeb.OrganizationDriveBrowse.delete_file(
               user["id"],
               group_id,
               conn.query_params["path"],
               expected_etag: conn.query_params["expected_etag"]
             ) do
          {:ok, result} ->
            send_json(conn, 200, result)

          :not_team ->
            send_error(conn, 403, :forbidden)

          {:error, :changed} ->
            send_error(conn, 409, :changed)

          {:error, :forbidden} ->
            comma_error(conn, :forbidden)

          {:error, reason} ->
            drive_error(conn, reason)
        end
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/agents/:agent_id/resources" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, group_scope} <- Comma.Workspaces.authorize_group(user, session, group_id),
           %{"ref" => ref} = params when map_size(params) == 1 <- conn.body_params || %{},
           {:ok, body} <- Comma.AgentResources.fetch_blob(group_scope, agent_id, ref) do
        conn
        |> put_resp_header("cache-control", "private, no-store")
        |> put_resp_header("content-type", "application/octet-stream")
        |> put_resp_header("x-content-type-options", "nosniff")
        |> send_resp(200, body)
      else
        {:error, :not_found} -> send_error(conn, 404, :not_found)
        {:error, :forbidden} -> send_error(conn, 403, :forbidden)
        {:error, _internal_reason} -> send_error(conn, 503, :workspace_unavailable)
        _invalid -> send_error(conn, 400, :invalid_resource_ref)
      end
    end)
  end

  # An attachment is addressed by the message it arrived on, not by a workspace
  # path: reading one is exactly as authorized as reading that message.
  get "/v1/comma/groups/:group_id/conversations/:conversation_id/messages/:message_id/attachments/:index" do
    with_user(conn, fn user, session ->
      send_conversation_attachment(
        conn,
        user,
        session,
        group_id,
        conversation_id,
        message_id,
        index
      )
    end)
  end

  # The attachment as a composer file, stored as an upload is but by reference
  # to the same blob (Comma.GroupFiles.store_attachment/2). Authorized as an
  # upload: a full session in the Group, which reads every attachment there.
  post "/v1/comma/groups/:group_id/conversations/:conversation_id/messages/:message_id/attachments/:index/workspace-file" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, group_scope} <- Comma.Workspaces.authorize_group(user, session, group_id),
           {:ok, index} <- Comma.ConversationAttachments.parse_index(index) do
        case Comma.ConversationAttachments.open(group_scope, conversation_id, message_id, index) do
          {:ok, attachment} ->
            case Comma.GroupFiles.store_attachment(group_scope, attachment) do
              {:ok, file} -> send_json(conn, 201, file)
              {:error, reason} -> comma_error(conn, reason)
            end

          {:error, reason} ->
            group_file_read_error(conn, reason)
        end
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  # A URL a client's media element or download reads the attachment from, in
  # ranges, without a session of its own: the blob store's signed URL, so the
  # bytes never pass through here. The session that asks for it must read the
  # attachment now; nothing stops the URL before it expires
  # (Comma.ConversationAttachments.media_ttl_seconds/0).
  post "/v1/comma/groups/:group_id/conversations/:conversation_id/messages/:message_id/attachments/:index/media" do
    with_user(conn, fn user, session ->
      with :ok <- authorize_task_attachment_session(user, session, group_id, conversation_id),
           {:ok, group_scope} <- Comma.Workspaces.authorize_group(user, session, group_id),
           {:ok, index} <- Comma.ConversationAttachments.parse_index(index) do
        with {:ok, attachment} <-
               Comma.ConversationAttachments.open(
                 group_scope,
                 conversation_id,
                 message_id,
                 index
               ),
             {:ok, url} <-
               Comma.ConversationAttachments.presign(
                 attachment,
                 Comma.ConversationAttachments.media_ttl_seconds()
               ) do
          send_json(conn, 200, %{
            "url" => url,
            "expires_at" =>
              SystemsClock.system_time(:second) +
                Comma.ConversationAttachments.media_ttl_seconds()
          })
        else
          {:error, reason} -> group_file_read_error(conn, reason)
        end
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id", private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      case authorize_workspace_route(conn, user, session, workspace_id) do
        {:ok, workspace} -> send_json(conn, 200, Comma.Workspaces.public(workspace))
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  patch "/v1/comma/workspaces/:workspace_id", workspace_policy: :operation do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <-
             Comma.Workspaces.update(user, session, workspace_id, conn.body_params || %{}) do
        send_json(conn, 200, Comma.Workspaces.public(workspace))
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/billing/plans" do
    with {:ok, plans} <- comma_billing_plans() do
      conn
      |> put_resp_header("cache-control", "no-store")
      |> send_json(200, %{
        "data" => Enum.map(plans, &public_sale_billing_plan/1),
        "signup_credits" => Comma.Billing.SignupCredits.public_policy()
      })
    else
      {:error, reason} -> comma_error(conn, reason)
    end
  end

  get "/v1/comma/workspaces/:workspace_id/billing/summary",
    private: %{workspace_capability: :workspace} do
    with_user(conn, fn user, session ->
      with {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id) do
        send_json(conn, 200, billing_summary(workspace))
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/billing/checkout",
    private: %{workspace_capability: :personal_billing} do
    with_user(conn, fn user, session ->
      attrs = conn.body_params || %{}

      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, checkout} <- observed_checkout(workspace, user, attrs) do
        send_json(conn, 201, public_billing_session(checkout))
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/workspaces/:workspace_id/billing/auto-topup",
    private: %{workspace_capability: :personal_billing} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, worker} <- auto_topup_worker() do
        send_json(conn, 200, worker.personal_settings(workspace["billing_account_id"]))
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/workspaces/:workspace_id/billing/auto-topup",
    private: %{workspace_capability: :personal_billing} do
    with_user(conn, fn user, session ->
      body = conn.body_params || %{}

      attrs = %{
        enabled: body["enabled"],
        threshold_credits: body["threshold_credits"],
        pack_version: body["pack_version"],
        monthly_cap_credits: body["monthly_cap_credits"]
      }

      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, worker} <- auto_topup_worker(),
           {:ok, settings} <-
             worker.update_personal_settings(workspace["billing_account_id"], attrs) do
        send_json(conn, 200, settings)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/billing/subscription/change",
    private: %{workspace_capability: :personal_billing} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, portal} <-
             create_subscription_change(workspace, user, conn.body_params || %{}, :change) do
        send_json(conn, 201, portal)
      else
        {:error, reason} -> subscription_change_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/billing/subscription/preview",
    private: %{workspace_capability: :personal_billing} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, preview} <-
             create_subscription_change(workspace, user, conn.body_params || %{}, :preview) do
        send_json(conn, 200, preview)
      else
        {:error, reason} -> subscription_change_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/billing/subscription/cancel",
    private: %{workspace_capability: :personal_billing} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, attrs} <- subscription_provider_attrs(workspace, user, conn.body_params || %{}),
           {:ok, result} <- BillingStripe.cancel_subscription_renewal(attrs) do
        send_json(conn, 200, result)
      else
        {:error, reason} -> subscription_change_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/billing/redeem",
    private: %{workspace_capability: :personal_billing} do
    with_user(conn, fn user, session ->
      attrs = conn.body_params || %{}

      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, command} <-
             BillingCommerce.RedeemCodeCommands.legacy_apply(%{
               "code" => attrs["code"],
               "billing_account_id" => workspace["billing_account_id"],
               "surface" => "comma",
               "product_owner_type" => "workspace",
               "product_owner_id" => workspace["id"],
               "idempotency_key" => attrs["client_request_id"],
               "operator" => %{
                 "id" => user["id"],
                 "type" => "comma_user",
                 "reason" => "self_service_redeem"
               },
               "metadata" => %{"channel" => "comma_paywall"}
             }),
           {:ok, result} <- apply_redeem_code(command) do
        CommaWeb.CheckoutAnalytics.redeemed(user["id"], workspace, result)
        send_json(conn, 201, public_redemption_result(result))
      else
        {:error, reason} -> redeem_command_error(conn, reason)
      end
    end)
  end

  # Starts an App Store purchase: the client passes `account_token` to StoreKit
  # as `appAccountToken`, so the purchase is recorded for this Billing Account.
  post "/v1/comma/workspaces/:workspace_id/billing/store/intent",
    private: %{workspace_capability: :personal_billing} do
    with_user(conn, fn user, session ->
      attrs = conn.body_params || %{}

      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           :ok <- apple_provider(attrs),
           {:ok, plan} <- purchase_plan(attrs, :apple),
           :ok <- store_subscription_allowed(workspace, plan),
           {:ok, token} <- BillingApple.account_token(billing_owner(workspace)) do
        CommaWeb.CheckoutAnalytics.store_started(user["id"], workspace, plan.provider_lookup_key)

        send_json(conn, 201, %{
          "provider" => "apple",
          "product_id" => plan.provider_lookup_key,
          "account_token" => token
        })
      else
        {:error, reason} -> store_error(conn, reason)
      end
    end)
  end

  # The client reports a finished StoreKit transaction. The server reads it from
  # the App Store and records it; the client then finishes the transaction.
  post "/v1/comma/workspaces/:workspace_id/billing/store/transactions",
    private: %{workspace_capability: :personal_billing} do
    with_user(conn, fn user, session ->
      attrs = conn.body_params || %{}

      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           :ok <- apple_provider(attrs),
           {:ok, _result} = recorded <-
             BillingApple.sync_transaction(attrs["transaction_id"], &billing_owner_email/1) do
        CommaWeb.CheckoutAnalytics.store_completed(user["id"], workspace, recorded)
        send_json(conn, 200, %{"recorded" => true})
      else
        {:error, reason} -> store_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/workspaces/:workspace_id/billing/portal",
    private: %{workspace_capability: :personal_billing} do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, portal} <- create_portal(workspace, user, conn.body_params || %{}) do
        send_json(conn, 201, public_billing_session(portal))
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/conversations" do
    with_user(conn, fn user, session ->
      opts = [
        limit: conn.query_params["limit"],
        cursor: conn.query_params["cursor"],
        archive: conn.query_params["archive"]
      ]

      case Comma.Conversations.list_page(user, session, group_id, opts) do
        {:ok, page} ->
          shared =
            Comma.TaskShares.shared_conversation_ids(
              group_id,
              Enum.map(page["data"], & &1["id"])
            )

          send_json_with_etag(
            conn,
            200,
            Map.update!(
              page,
              "data",
              &Enum.map(&1, fn conversation ->
                conversation
                |> Comma.Conversations.public()
                |> put_shared(shared)
              end)
            )
          )

        {:error, reason} ->
          conversation_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/conversations/search" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.search(
             user,
             session,
             group_id,
             conn.query_params["q"],
             limit: conn.query_params["limit"]
           ) do
        {:ok, results} -> send_json(conn, 200, results)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  # The Messages of one Task whose text matches q, oldest first.
  get "/v1/comma/groups/:group_id/conversations/:conversation_id/search" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.search_task_messages(
             user,
             session,
             group_id,
             conversation_id,
             conn.query_params["q"]
           ) do
        {:ok, results} -> send_json(conn, 200, results)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  # The files Agents attached to the Group's Tasks: one Task's with
  # conversation_id, a file-name search with q.
  get "/v1/comma/groups/:group_id/task-files" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.list_task_files(user, session, group_id, conn.query_params) do
        {:ok, page} -> send_json(conn, 200, page)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  # Read-only Task Feed projection over canonical Tasks and milestones.
  get "/v1/comma/groups/:group_id/task-feed" do
    with_user(conn, fn user, session ->
      case Comma.TaskFeed.list(user, session, group_id, conn.query_params) do
        {:ok, page} -> send_json_with_etag(conn, 200, page)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/conversation-pins" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.list_pinned_tasks(user, session, group_id) do
        {:ok, pins} -> send_json_with_etag(conn, 200, pins)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/conversations/events" do
    with_user(conn, fn user, session ->
      wait_ms = task_list_sse_wait_ms(conn.query_params["wait"])

      if conn.query_params["changes"] == "1" do
        send_group_changes(conn, user, session, group_id, wait_ms)
      else
        send_task_list_events(conn, user, session, group_id, wait_ms)
      end
    end)
  end

  defp send_group_changes(conn, user, session, group_id, wait_ms) do
    if conn.query_params["conversation_id"] in [nil, ""] do
      case Comma.Conversations.change_events(user, session, group_id) do
        {:ok, context} -> send_group_change_sse(conn, context, wait_ms)
        {:error, reason} -> conversation_error(conn, reason)
      end
    else
      send_json(conn, 400, %{error: "changes_feed_takes_no_conversation_id"})
    end
  end

  defp send_task_list_events(conn, user, session, group_id, wait_ms) do
    case Comma.Conversations.list_events(
           user,
           session,
           group_id,
           conn.query_params["conversation_id"]
         ) do
      {:ok, stream_context} ->
        stream_context =
          stream_context
          |> with_station_tasks(conn.query_params["with"], user)
          |> with_task_requests(conn.query_params["with"], user)
          |> with_swarm_task_requests(conn.query_params["with"], user, session)
          |> with_team_colleagues(conn.query_params["with"])
          |> with_team_org(conn.query_params["with"])

        send_task_list_sse(conn, stream_context, wait_ms)

      {:error, reason} ->
        conversation_error(conn, reason)
    end
  end

  # `?with=station_tasks`: the stream also says when the Group's
  # station-hosted Tasks changed (`station_tasks_invalidated`). Only clients
  # that ask get the event; one that cannot subscribe gets the stream without it.
  defp with_station_tasks(%{conversation_id: nil} = stream_context, with, user)
       when is_binary(with) do
    if "station_tasks" in String.split(with, ",") do
      workspace =
        if is_map(user) and is_binary(user["id"]),
          do: Map.put(stream_context.workspace, "viewer_user_id", user["id"]),
          else: stream_context.workspace

      Map.put(
        stream_context,
        :station_tasks,
        Comma.Conversations.subscribe_station_tasks(workspace) == :ok
      )
    else
      stream_context
    end
  end

  defp with_station_tasks(stream_context, _with, _user), do: stream_context

  # `?with=task_requests`: the stream also says when a request to the
  # Workspace came or was withdrawn, and when a request the person sent was
  # decided or its Task reported (`task_requests_invalidated`). Only the
  # Workspace's owner opens this stream.
  defp with_task_requests(%{conversation_id: nil} = stream_context, with, user)
       when is_binary(with) do
    if "task_requests" in String.split(with, ","),
      do:
        Map.merge(stream_context, %{
          task_requests: Comma.TaskRequests.subscribe_incoming(stream_context.workspace) == :ok,
          sent_task_requests:
            Comma.TaskRequests.subscribe_sent(user, stream_context.workspace) == :ok
        }),
      else: stream_context
  end

  defp with_task_requests(stream_context, _with, _user), do: stream_context

  # `?with=team_colleagues`: in a team Workspace, the stream also says when a
  # member of its org joined or left (`team_colleagues_invalidated`), so People
  # reads its colleagues again.
  defp with_team_colleagues(%{conversation_id: nil, workspace: workspace} = context, with)
       when is_binary(with) do
    if "team_colleagues" in String.split(with, ",") and
         Comma.TeamWorkspaces.subscribe_colleagues(workspace) == :ok,
       do: Map.put(context, :team_colleagues, workspace["org_id"]),
       else: context
  end

  defp with_team_colleagues(context, _with), do: context

  # `?with=team_org`: in a team Workspace, the stream also says when the org's
  # projected profile (name, slug, icon, status, model policy) changed
  # (`team_org_invalidated`), so the client reads its workspaces again.
  defp with_team_org(%{conversation_id: nil, workspace: workspace} = context, with)
       when is_binary(with) do
    if "team_org" in String.split(with, ",") and
         Comma.TeamWorkspaces.subscribe_org(workspace) == :ok,
       do: Map.put(context, :team_org, workspace["org_id"]),
       else: context
  end

  defp with_team_org(context, _with), do: context

  defp with_swarm_task_requests(
         %{conversation_id: nil, workspace: workspace} = context,
         with,
         user,
         session
       )
       when is_binary(with) do
    if session["restricted"] != true and "swarm_task_requests" in String.split(with, ",") and
         Capabilities.allowed?(workspace["kind"], :cft_swarm_requests) do
      Map.put(
        context,
        :swarm_task_requests,
        Comma.SwarmTaskRequests.subscribe(user["id"], workspace["id"]) == :ok
      )
    else
      context
    end
  end

  defp with_swarm_task_requests(context, _with, _user, _session), do: context

  defp task_request_stream_domain(workspace) do
    org_id = workspace["org_id"]

    if is_binary(org_id) and org_id != "" and
         Capabilities.allowed?(workspace["kind"], :org_task_requests),
       do: {:org, org_id},
       else: :personal
  end

  # The Tasks the Group's stations host, as they last reported them.
  get "/v1/comma/groups/:group_id/station-tasks" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.station_tasks(user, session, group_id) do
        {:ok, result} -> send_json_with_etag(conn, 200, result)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/task-summaries" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.task_summaries(
             user,
             session,
             group_id,
             String.split(conn.query_params["ids"] || "", ",", trim: true)
           ) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/conversations/:conversation_id/archive" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.set_task_archived(
             user,
             session,
             group_id,
             conversation_id,
             :archive,
             conn.body_params
           ) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/conversations/:conversation_id/unarchive" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.set_task_archived(
             user,
             session,
             group_id,
             conversation_id,
             :unarchive,
             conn.body_params
           ) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/conversations/:conversation_id" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.get(
             user,
             session,
             group_id,
             conversation_id,
             [message_limit: parse_int(conn.query_params["message_limit"], 1000)] ++
               conversation_resume_options(conn)
           ) do
        {:ok, conversation} ->
          shared = Comma.TaskShares.shared_conversation_ids(group_id, [conversation["id"]])
          send_json_with_etag(conn, 200, put_shared(conversation, shared))

        {:error, reason} ->
          conversation_error(conn, reason)
      end
    end)
  end

  # An Agent's requests to a person in a Conversation: its request cards (CommaWeb.AgentRequestEndpoints).
  get "/v1/comma/location-requests/events" do
    CommaWeb.AgentRequestEndpoints.location_events(conn)
  end

  get "/v1/comma/groups/:group_id/conversations/:conversation_id/requests" do
    CommaWeb.AgentRequestEndpoints.list(conn, group_id, conversation_id)
  end

  get "/v1/comma/groups/:group_id/conversations/:conversation_id/requests/events" do
    CommaWeb.AgentRequestEndpoints.events(conn, group_id, conversation_id)
  end

  post "/v1/comma/groups/:group_id/conversations/:conversation_id/requests/:request_id/input" do
    CommaWeb.AgentRequestEndpoints.input(conn, group_id, conversation_id, request_id)
  end

  post "/v1/comma/groups/:group_id/conversations/:conversation_id/requests/:request_id/location" do
    CommaWeb.AgentRequestEndpoints.share_location(conn, group_id, conversation_id, request_id)
  end

  post "/v1/comma/groups/:group_id/conversations/:conversation_id/requests/:request_id/decline" do
    CommaWeb.AgentRequestEndpoints.decline(conn, group_id, conversation_id, request_id)
  end

  post "/v1/comma/groups/:group_id/conversations/:conversation_id/requests/:request_id/decision" do
    CommaWeb.AgentRequestEndpoints.decide(conn, group_id, conversation_id, request_id)
  end

  post "/v1/comma/groups/:group_id/conversations/:conversation_id/requests/:request_id/task-create" do
    CommaWeb.AgentRequestEndpoints.complete_task_create(
      conn,
      group_id,
      conversation_id,
      request_id
    )
  end

  get "/v1/comma/groups/:group_id/standing-memory" do
    CommaWeb.StandingMemoryEndpoints.get(conn, group_id)
  end

  post "/v1/comma/groups/:group_id/standing-memory/operations" do
    CommaWeb.StandingMemoryEndpoints.apply_operations(conn, group_id)
  end

  put "/v1/comma/groups/:group_id/standing-memory/settings" do
    CommaWeb.StandingMemoryEndpoints.update_settings(conn, group_id)
  end

  delete "/v1/comma/groups/:group_id/standing-memory" do
    CommaWeb.StandingMemoryEndpoints.clear_all(conn, group_id)
  end

  get "/v1/comma/groups/:group_id/conversations/:conversation_id/participants/:participant_id/history/events" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.participant_history(
             user,
             session,
             group_id,
             conversation_id,
             participant_id,
             stream: true
           ) do
        {:ok, context} ->
          window =
            case Integer.parse(conn.query_params["wait_ms"] || "55000") do
              {ms, ""} -> min(55_000, max(100, ms))
              _ -> 55_000
            end

          CommaWeb.ParticipantHistoryStream.send(
            conn,
            context,
            conn.query_params["after"],
            window
          )

        {:error, reason} ->
          conversation_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/conversations/:conversation_id/participants/:participant_id/history" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.participant_history(
             user,
             session,
             group_id,
             conversation_id,
             participant_id,
             limit: conn.query_params["limit"],
             before: conn.query_params["before"]
           ) do
        {:ok, page} ->
          conn |> put_resp_header("cache-control", "private, no-store") |> send_json(200, page)

        {:error, reason} ->
          conversation_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/conversations/:conversation_id/preview" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.preview(user, session, group_id, conversation_id,
             include_worker: conn.query_params["include_worker"] == "true"
           ) do
        {:ok, preview} -> send_json_with_etag(conn, 200, preview)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  patch "/v1/comma/groups/:group_id/conversations/:conversation_id" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.update(
             user,
             session,
             group_id,
             conversation_id,
             conn.body_params || %{}
           ) do
        {:ok, conversation} -> send_json(conn, 200, conversation)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/conversations/:conversation_id/share" do
    with_user(conn, fn user, session ->
      case Comma.TaskShares.get(user, session, group_id, conversation_id) do
        {:ok, share} -> send_json(conn, 200, CommaWeb.TaskShareEndpoints.owner_json(share))
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/groups/:group_id/conversations/:conversation_id/share" do
    with_user(conn, fn user, session ->
      case Comma.TaskShares.publish(user, session, group_id, conversation_id) do
        {:ok, share} -> send_json(conn, 200, CommaWeb.TaskShareEndpoints.owner_json(share))
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/conversations/:conversation_id/share/reset" do
    with_user(conn, fn user, session ->
      case Comma.TaskShares.reset(user, session, group_id, conversation_id) do
        {:ok, share} -> send_json(conn, 200, CommaWeb.TaskShareEndpoints.owner_json(share))
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/groups/:group_id/conversations/:conversation_id/share" do
    with_user(conn, fn user, session ->
      case Comma.TaskShares.revoke(user, session, group_id, conversation_id) do
        :ok -> send_json(conn, 200, %{revoked: true})
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/task-shares" do
    with_user(conn, fn user, session ->
      opts = [limit: conn.query_params["limit"], cursor: conn.query_params["cursor"]]

      case Comma.TaskShares.list(user, session, group_id, opts) do
        {:ok, page} ->
          send_json(
            conn,
            200,
            Map.update!(
              page,
              "data",
              &Enum.map(&1, fn share -> CommaWeb.TaskShareEndpoints.owner_json(share) end)
            )
          )

        {:error, reason} ->
          conversation_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/conversations/:conversation_id/document-share" do
    with_user(conn, fn user, session ->
      case Comma.DocumentShares.get(
             user,
             session,
             group_id,
             conversation_id,
             conn.query_params["file_name"]
           ) do
        {:ok, share} -> send_json(conn, 200, CommaWeb.TaskShareEndpoints.owner_json(share))
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/groups/:group_id/conversations/:conversation_id/document-share" do
    with_user(conn, fn user, session ->
      case Comma.DocumentShares.publish(
             user,
             session,
             group_id,
             conversation_id,
             conn.body_params["message_id"],
             conn.body_params["index"]
           ) do
        {:ok, share} -> send_json(conn, 200, CommaWeb.TaskShareEndpoints.owner_json(share))
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/conversations/:conversation_id/document-share/reset" do
    with_user(conn, fn user, session ->
      case Comma.DocumentShares.reset(
             user,
             session,
             group_id,
             conversation_id,
             conn.query_params["file_name"]
           ) do
        {:ok, share} -> send_json(conn, 200, CommaWeb.TaskShareEndpoints.owner_json(share))
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/groups/:group_id/conversations/:conversation_id/document-share" do
    with_user(conn, fn user, session ->
      case Comma.DocumentShares.revoke(
             user,
             session,
             group_id,
             conversation_id,
             conn.query_params["file_name"]
           ) do
        :ok -> send_json(conn, 200, %{revoked: true})
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/document-shares" do
    with_user(conn, fn user, session ->
      opts = [limit: conn.query_params["limit"], cursor: conn.query_params["cursor"]]

      case Comma.DocumentShares.list(user, session, group_id, opts) do
        {:ok, page} ->
          send_json(
            conn,
            200,
            Map.update!(
              page,
              "data",
              &Enum.map(&1, fn share -> CommaWeb.TaskShareEndpoints.owner_json(share) end)
            )
          )

        {:error, reason} ->
          conversation_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/task-order" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.get_task_order(user, session, group_id) do
        {:ok, orders} -> send_json(conn, 200, orders)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/groups/:group_id/task-order/:bucket" do
    with_user(conn, fn user, session ->
      ids = (conn.body_params || %{})["ids"]

      case Comma.Conversations.put_task_order(user, session, group_id, bucket, ids) do
        {:ok, orders} -> send_json(conn, 200, orders)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  # ---- task labels (catalog + human confirmation of agent proposals) ----

  get "/v1/comma/groups/:group_id/task-labels" do
    with_user(conn, fn user, session ->
      case Comma.TaskLabels.list(user, session, group_id) do
        {:ok, catalog} -> send_json(conn, 200, catalog)
        {:error, reason} -> task_label_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/task-labels" do
    with_user(conn, fn user, session ->
      case Comma.TaskLabels.create(user, session, group_id, conn.body_params || %{}) do
        {:ok, catalog} -> send_json(conn, 201, catalog)
        {:error, reason} -> task_label_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/condensed-workspace" do
    with_user(conn, fn user, session ->
      case Comma.CondensedWorkspace.get(user, session, group_id) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> condensed_workspace_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/groups/:group_id/condensed-workspace/settings" do
    with_user(conn, fn user, session ->
      case Comma.CondensedWorkspace.update_settings(
             user,
             session,
             group_id,
             conn.body_params || %{}
           ) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> condensed_workspace_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/condensed-workspace/operations" do
    with_user(conn, fn user, session ->
      case Comma.CondensedWorkspace.update(user, session, group_id, conn.body_params || %{}) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> condensed_workspace_error(conn, reason)
      end
    end)
  end

  # Drive's System Files space (`Comma.SystemFiles`): the Router's memory and
  # import archive, plus its effective instructions, which the owner may replace.
  get "/v1/comma/groups/:group_id/system-files" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, page} <- Comma.SystemFiles.list(user, session, group_id, conn.query_params) do
        conn |> put_resp_header("cache-control", "no-store") |> send_json(200, page)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/system-files/content" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, file} <-
             Comma.SystemFiles.read(user, session, group_id, conn.query_params["path"]) do
        conn |> put_resp_header("cache-control", "no-store") |> send_json(200, file)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/groups/:group_id/system-files/content" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, file} <-
             Comma.SystemFiles.write(user, session, group_id, conn.body_params || %{}) do
        send_json(conn, 200, file)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/groups/:group_id/system-files/content" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, result} <-
             Comma.SystemFiles.delete(user, session, group_id, conn.query_params) do
        send_json(conn, 200, result)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/system-files/instructions" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, result} <- Comma.SystemFiles.instructions(user, session, group_id) do
        conn |> put_resp_header("cache-control", "no-store") |> send_json(200, result)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/groups/:group_id/system-files/instructions" do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, result} <-
             Comma.SystemFiles.write_instructions(
               user,
               session,
               group_id,
               conn.body_params || %{}
             ) do
        send_json(conn, 200, result)
      else
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  patch "/v1/comma/groups/:group_id/task-labels/policy" do
    with_user(conn, fn user, session ->
      case Comma.TaskLabels.update_policy(user, session, group_id, conn.body_params || %{}) do
        {:ok, catalog} -> send_json(conn, 200, catalog)
        {:error, reason} -> task_label_error(conn, reason)
      end
    end)
  end

  patch "/v1/comma/groups/:group_id/task-labels/:label_id" do
    with_user(conn, fn user, session ->
      case Comma.TaskLabels.update(user, session, group_id, label_id, conn.body_params || %{}) do
        {:ok, catalog} -> send_json(conn, 200, catalog)
        {:error, reason} -> task_label_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/groups/:group_id/task-labels/:label_id" do
    with_user(conn, fn user, session ->
      case Comma.TaskLabels.delete(user, session, group_id, label_id) do
        {:ok, catalog} -> send_json(conn, 200, catalog)
        {:error, reason} -> task_label_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/task-labels/proposals/:proposal_id/resolve" do
    with_user(conn, fn user, session ->
      case Comma.TaskLabels.resolve_proposal(
             user,
             session,
             group_id,
             proposal_id,
             conn.body_params || %{}
           ) do
        {:ok, catalog} -> send_json(conn, 200, catalog)
        {:error, reason} -> task_label_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/groups/:group_id/conversations/:conversation_id/pin" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.pin_task(user, session, group_id, conversation_id) do
        {:ok, pin} -> send_json(conn, 200, pin)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  delete "/v1/comma/groups/:group_id/conversations/:conversation_id/pin" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.unpin_task(user, session, group_id, conversation_id) do
        :ok -> send_resp(conn, 204, "")
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/conversations/:conversation_id/messages" do
    with_user(conn, fn user, session ->
      body_params = conn.body_params || %{}

      case Comma.Conversations.send_message(
             user,
             session,
             group_id,
             conversation_id,
             body_params,
             conversation_transcript_options(conn)
           ) do
        {:ok, conversation} ->
          send_json(conn, 202, conversation)

        {:error, reason} ->
          log_conversation_send_conflict(group_id, conversation_id, body_params, reason)
          conversation_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/conversations/:conversation_id/status" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.set_task_status(
             user,
             session,
             group_id,
             conversation_id,
             conn.body_params || %{},
             conversation_transcript_options(conn)
           ) do
        {:ok, conversation} -> send_json(conn, 200, conversation)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/groups/:group_id/conversations/:conversation_id/run" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.set_task_run(
             user,
             session,
             group_id,
             conversation_id,
             conn.body_params || %{},
             conversation_transcript_options(conn)
           ) do
        {:ok, conversation} -> send_json(conn, 200, conversation)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/conversations/:conversation_id/accept" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.accept_task_review(
             user,
             session,
             group_id,
             conversation_id,
             conn.body_params || %{},
             conversation_transcript_options(conn)
           ) do
        {:ok, conversation} -> send_json(conn, 200, conversation)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/conversations/:conversation_id/suggestions" do
    with_user(conn, fn user, session ->
      case Comma.ChatSuggestions.generate_response(user, session, group_id, conversation_id,
             locale: conn.query_params["locale"],
             message_id: conn.query_params["message_id"],
             known_target_message_id: conn.query_params["known_target_message_id"]
           ) do
        {:ok, %{data: suggestions, status: status, target_message_id: target_message_id}} ->
          send_json(conn, 200, %{
            "data" => suggestions,
            "status" => status,
            "target_message_id" => target_message_id
          })

        {:error, reason} ->
          conversation_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/conversations/:conversation_id/messages" do
    with_user(conn, fn user, session ->
      page_opts =
        [
          before: conn.query_params["before"],
          after: conn.query_params["after"],
          around: conn.query_params["around"],
          limit: conn.query_params["limit"],
          view: conn.query_params["view"],
          scope: conn.query_params["scope"],
          open_question_ids: parse_open_question_ids(conn)
        ]
        |> Enum.reject(fn {_key, value} -> value in [nil, "", []] end)

      if page_opts == [] do
        case Comma.Conversations.messages(user, session, group_id, conversation_id) do
          {:ok, messages} -> send_json_with_etag(conn, 200, %{"data" => messages})
          {:error, reason} -> conversation_error(conn, reason)
        end
      else
        case Comma.Conversations.message_page(user, session, group_id, conversation_id, page_opts) do
          {:ok, page} -> send_json_with_etag(conn, 200, message_page_json(page))
          {:error, reason} -> conversation_error(conn, reason)
        end
      end
    end)
  end

  defp message_page_json(page) do
    %{
      "data" => page["messages"],
      "covered" => sequence_span(page["covered"], "first_seq", "last_seq"),
      "has_older" => page["has_older"],
      "has_newer" => page["has_newer"],
      "bounds" => sequence_span(page["bounds"], "head_seq", "tail_seq")
    }
    |> maybe_put_page_field("threads_indexed", page["threads_indexed"])
    |> maybe_put_page_field("applied_scope", page["applied_scope"])
    |> maybe_put_page_field("question_answers", page["question_answers"])
  end

  defp maybe_put_page_field(map, _key, nil), do: map
  defp maybe_put_page_field(map, key, value), do: Map.put(map, key, value)

  defp sequence_span(nil, _first_key, _last_key), do: nil

  defp sequence_span(span, first_key, last_key),
    do: %{"first" => span[first_key], "last" => span[last_key]}

  get "/v1/comma/groups/:group_id/conversations/:conversation_id/messages/:message_id/context" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.message_context(
             user,
             session,
             group_id,
             conversation_id,
             message_id
           ) do
        {:ok, messages} -> send_json_with_etag(conn, 200, %{"data" => messages})
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/conversations/:conversation_id/messages/:message_id/interactions" do
    with_user(conn, fn user, session ->
      case CommaWeb.Proactive.record_interaction_receipt(
             user,
             session,
             group_id,
             conversation_id,
             message_id,
             conn.body_params
           ) do
        :ok ->
          send_resp(conn, 204, "")

        {:error, {:bad_request, _reason}} ->
          send_error(conn, 400, :invalid_proactive_interaction)

        {:error, :interaction_not_applicable} ->
          send_error(conn, 422, :interaction_not_applicable)

        {:error, :forbidden} ->
          send_error(conn, 403, :forbidden)

        {:error, :not_found} ->
          send_error(conn, 404, :not_found)

        {:error, reason} ->
          conversation_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/conversations/:conversation_id/threads" do
    with_user(conn, fn user, session ->
      opts =
        [
          limit: conn.query_params["limit"],
          cursor: conn.query_params["cursor"],
          unread_only: conn.query_params["unread_only"],
          platform: conn.query_params["platform"],
          include_muted: conn.query_params["include_muted"]
        ]
        |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)

      case Comma.RouterThreads.list_threads(user, session, group_id, conversation_id, opts) do
        {:ok, body} -> send_json_with_etag(conn, 200, body)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/conversations/:conversation_id/threads/read-all" do
    with_user(conn, fn user, session ->
      case Comma.RouterThreads.mark_all_read(
             user,
             session,
             group_id,
             conversation_id,
             conn.body_params || %{}
           ) do
        {:ok, body} -> send_json(conn, 200, body)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/conversations/:conversation_id/threads/:root_message_id/messages" do
    with_user(conn, fn user, session ->
      opts =
        [
          before: conn.query_params["before"],
          after: conn.query_params["after"],
          around: conn.query_params["around"],
          limit: conn.query_params["limit"]
        ]
        |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)

      case Comma.RouterThreads.thread_messages(
             user,
             session,
             group_id,
             conversation_id,
             root_message_id,
             opts
           ) do
        {:ok, body} -> send_json_with_etag(conn, 200, body)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/conversations/:conversation_id/threads/:root_message_id/read" do
    with_user(conn, fn user, session ->
      case Comma.RouterThreads.mark_read(
             user,
             session,
             group_id,
             conversation_id,
             root_message_id,
             conn.body_params || %{}
           ) do
        {:ok, body} -> send_json(conn, 200, body)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  put "/v1/comma/groups/:group_id/conversations/:conversation_id/threads/:root_message_id/mute" do
    with_user(conn, fn user, session ->
      case Comma.RouterThreads.set_muted(
             user,
             session,
             group_id,
             conversation_id,
             root_message_id,
             conn.body_params || %{}
           ) do
        {:ok, body} -> send_json(conn, 200, body)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  get "/v1/comma/groups/:group_id/conversations/:conversation_id/events" do
    with_user(conn, fn user, session ->
      wait_param = conn.query_params["wait"]
      wait_ms = comma_sse_wait_ms(wait_param)
      stream_window_ms = comma_sse_stream_window_ms(wait_param, wait_ms)

      case Comma.Conversations.events(
             user,
             session,
             group_id,
             conversation_id,
             conversation_transcript_options(conn) ++ conversation_resume_options(conn)
           ) do
        {:ok, snapshot, events, stream_context} ->
          send_comma_sse(
            conn,
            conversation_id,
            snapshot,
            events,
            stream_context,
            wait_ms,
            stream_window_ms
          )

        {:error, reason} ->
          conversation_error(conn, reason)
      end
    end)
  end

  post "/v1/comma/groups/:group_id/conversations/:conversation_id/cancel" do
    with_user(conn, fn user, session ->
      case Comma.Conversations.cancel(user, session, group_id, conversation_id) do
        {:ok, conversation} -> send_json(conn, 200, conversation)
        {:error, reason} -> conversation_error(conn, reason)
      end
    end)
  end

  match _ do
    send_json(conn, 404, %{error: "not_found"})
  end

  def cache_body(conn, opts), do: read_cached_body(conn, opts, [])

  defp read_cached_body(conn, opts, acc) do
    case Plug.Conn.read_body(conn, opts) do
      {:ok, body, conn} ->
        raw_body = IO.iodata_to_binary(Enum.reverse([body | acc]))
        {:ok, raw_body, Plug.Conn.assign(conn, :raw_body, raw_body)}

      {:more, body, conn} ->
        read_cached_body(conn, opts, [body | acc])

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp with_admin_query(conn, fun) do
    if conn.assigns[:admin_actor] in [:ops, :comma_user] do
      fun.()
    else
      send_error(conn, 403, :forbidden)
    end
  end

  defp maybe_put_cmft_page_opt(opts, _key, nil), do: opts
  defp maybe_put_cmft_page_opt(opts, _key, ""), do: opts

  defp maybe_put_cmft_page_opt(opts, key, value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n >= 0 -> Keyword.put(opts, key, n)
      _ -> opts
    end
  end

  defp maybe_put_cmft_page_opt(opts, _key, _value), do: opts

  defp send_cmft_result(result, conn, ok_status \\ 200)

  defp send_cmft_result(:ok, conn, _ok_status), do: send_json(conn, 200, %{"ok" => true})
  defp send_cmft_result({:ok, data}, conn, ok_status), do: send_json(conn, ok_status, data)

  defp send_cmft_result({:error, :not_found}, conn, _),
    do: send_error(conn, 404, :not_found)

  defp send_cmft_result({:error, :sandbox_not_found}, conn, _),
    do: send_error(conn, 404, :sandbox_not_found)

  defp send_cmft_result({:error, :forbidden}, conn, _),
    do: send_error(conn, 403, :forbidden)

  defp send_cmft_result({:error, :no_eligible_cmft_station}, conn, _),
    do: send_json(conn, 422, %{"error" => "no_eligible_cmft_station"})

  defp send_cmft_result({:error, :pool_not_empty}, conn, _),
    do: send_json(conn, 409, %{"error" => "pool_not_empty"})

  defp send_cmft_result({:error, :oauth_handover_requires_reimport}, conn, _),
    do: send_json(conn, 409, %{"error" => "oauth_handover_requires_reimport"})

  defp send_cmft_result({:error, :sandbox_stopping}, conn, _),
    do: send_json(conn, 409, %{"error" => "sandbox_stopping"})

  defp send_cmft_result({:error, :account_unassigned}, conn, _),
    do: send_json(conn, 422, %{"error" => "account_unassigned"})

  defp send_cmft_result({:error, :sandbox_not_enrolled}, conn, _),
    do: send_json(conn, 422, %{"error" => "sandbox_not_enrolled"})

  defp send_cmft_result({:error, {:validation, details}}, conn, _),
    do: send_json(conn, 422, %{"error" => "validation_error", "details" => details})

  defp send_cmft_result({:error, {:l4es_error, reason, sandbox}}, conn, _),
    do:
      send_json(conn, 502, %{
        "error" => "l4es_error",
        "detail" => inspect(reason),
        "sandbox" => sandbox
      })

  defp send_cmft_result({:error, {:l4es_error, reason}}, conn, _),
    do: send_json(conn, 502, %{"error" => "l4es_error", "detail" => inspect(reason)})

  defp send_cmft_result({:error, {:roster_remove_failed, reason}}, conn, _),
    do: send_json(conn, 502, %{"error" => "roster_remove_failed", "detail" => inspect(reason)})

  defp send_cmft_result({:error, :not_configured}, conn, _),
    do: send_json(conn, 503, %{"error" => "subscription_storage_not_configured"})

  defp send_cmft_result({:error, :credential_open_failed}, conn, _),
    do: send_json(conn, 500, %{"error" => "credential_open_failed"})

  # A Swarm connects one Monoid workspace (`StillfailDevices.connect_swarm_line/3`).
  defp send_cmft_result({:error, :too_many_stillfail_stations}, conn, _),
    do: send_json(conn, 409, %{"error" => "too_many_stillfail_stations"})

  defp send_cmft_result({:error, :workspace_not_bound}, conn, _),
    do: send_json(conn, 409, %{"error" => "workspace_not_bound"})

  defp send_cmft_result({:error, :bft_subsystem_unavailable}, conn, _),
    do: send_json(conn, 503, %{"error" => "bft_subsystem_unavailable"})

  defp send_cmft_result({:error, reason}, conn, _),
    do: admin_command_error(conn, reason)

  defp run_agent_vmm_admin_command(conn, action, tenant_id, target_id, attrs) do
    case {conn.assigns[:admin_actor], conn.assigns[:comma_user]} do
      {:comma_user, actor_user} when is_map(actor_user) ->
        Comma.Admin.run_human_receipted_external_command(
          actor_user,
          action,
          attrs,
          agent_vmm_target_type(action),
          target_id,
          fn command_attrs, _actor, _contract ->
            with true <- action in SalixStore.AgentVMMAdminCommands.actions(),
                 true <- tenant_id != "invalid" and tenant_id != "",
                 revision when is_integer(revision) and revision >= 0 <-
                   command_attrs["expected_revision"] do
              command = %{
                action: action,
                tenant_id: tenant_id,
                target_id: target_id,
                expected_revision: revision
              }

              {:ok,
               %{
                 command: command,
                 target_type: agent_vmm_target_type(action),
                 target_id: target_id,
                 expected_confirmation: "#{action}:#{target_id}:#{revision}",
                 fingerprint: %{
                   "action" => action,
                   "tenant_id" => tenant_id,
                   "target_id" => target_id,
                   "expected_revision" => revision
                 }
               }}
            else
              false -> {:error, :not_found}
              _ -> {:error, :invalid_command}
            end
          end,
          fn command_id, command ->
            SalixStore.AgentVMMAdminCommands.execute(command_id, command)
          end,
          &SalixStore.AgentVMMAdminCommands.replay_receipt/2
        )

      _ ->
        {:error, :forbidden}
    end
  end

  defp agent_vmm_target_type("retry_agent_vmm_install"), do: "agent_vmm_registration"

  defp agent_vmm_target_type(action)
       when action in [
              "drain_compute_environment",
              "revoke_compute_environment",
              "create_shell_workload"
            ],
       do: "compute_environment"

  defp agent_vmm_target_type(_action), do: "agent_vmm_registration"

  defp agent_vmm_filters(params) do
    Map.take(
      params,
      ~w(group_id status desired_enabled q connection work issue updated_from updated_to)
    )
  end

  defp decode_agent_vmm_cursor(nil, _tenant_id, _filters), do: {:ok, nil}

  defp decode_agent_vmm_cursor(cursor, tenant_id, filters),
    do: SalixWeb.AgentVMMAdminCursor.decode(cursor, tenant_id, filters)

  defp encode_agent_vmm_cursor(nil, _tenant_id, _filters), do: {:ok, nil}

  defp encode_agent_vmm_cursor(cursor, tenant_id, filters),
    do: SalixWeb.AgentVMMAdminCursor.encode(tenant_id, cursor, filters)

  defp agent_vmm_query_error(conn, reason) when reason in [:invalid, :invalid_query],
    do: send_error(conn, 400, :invalid_query)

  defp agent_vmm_query_error(conn, :not_found), do: send_error(conn, 404, :not_found)
  defp agent_vmm_query_error(conn, _reason), do: send_error(conn, 503, :unavailable)

  # OAuth client commands 404 while the IdP surface is disabled — the
  # admin plane must not leak the feature's existence ahead of rollout.
  #
  # The strict command DTO is parsed BEFORE any audit intent exists
  # (run_human_external_command's prepare phase), so invalid input is
  # recorded as rejected and never consumes the idempotency key, and
  # the executed command is built from parsed data only. Client
  # resolution reads the database directly (Comma.OauthIdp.Clients), so
  # no cache-invalidation step exists on this path at all.
  defp run_oauth_client_command(conn, action, rejected_target_id, prepare) do
    if CommaWeb.OauthIdpEndpoints.enabled?() do
      attrs = (conn.body_params || %{}) |> Map.delete("admin_command_id")

      observe_admin_command(action, fn ->
        case conn.assigns[:admin_actor] do
          :ops ->
            with {:ok, prepared} <- prepare.(attrs) do
              execute_oauth_client_command(prepared.command)
            end

          :comma_user ->
            case conn.assigns[:comma_user] do
              actor_user when is_map(actor_user) ->
                Comma.Admin.run_human_external_command(
                  actor_user,
                  action,
                  attrs,
                  "oauth_client",
                  rejected_target_id,
                  fn command_attrs, _actor, _contract -> prepare.(command_attrs) end,
                  fn _command_id, command -> execute_oauth_client_command(command) end
                )

              _ ->
                {:error, :forbidden}
            end

          _ ->
            {:error, :forbidden}
        end
      end)
    else
      {:error, :not_found}
    end
  end

  defp oauth_lifecycle_prepared(operation, confirmation_slug, client_id) do
    %{
      command: {operation, client_id},
      target_type: "oauth_client",
      target_id: client_id,
      expected_confirmation: "#{confirmation_slug}:#{client_id}",
      fingerprint: %{"client_id" => client_id}
    }
  end

  defp execute_oauth_client_command({:create, command}),
    do: Comma.OauthIdp.ClientAdmin.execute_create(command)

  defp execute_oauth_client_command({:rotate, client_id}),
    do: Comma.OauthIdp.ClientAdmin.rotate_secret(client_id)

  defp execute_oauth_client_command({:disable, client_id}),
    do: Comma.OauthIdp.ClientAdmin.disable(client_id)

  defp execute_oauth_client_command({:enable, client_id}),
    do: Comma.OauthIdp.ClientAdmin.enable(client_id)

  defp send_mini_app_admin_result({:ok, app}, conn), do: send_json(conn, 200, app)
  defp send_mini_app_admin_result({:error, reason}, conn), do: admin_command_error(conn, reason)

  defp run_admin_command(
         conn,
         action,
         target_type,
         target_id,
         expected_confirmation,
         command
       ) do
    attrs = (conn.body_params || %{}) |> Map.delete("admin_command_id")

    observe_admin_command(action, fn ->
      case conn.assigns[:admin_actor] do
        :ops ->
          command.(:ops, attrs)

        :comma_user ->
          case conn.assigns[:comma_user] do
            actor_user when is_map(actor_user) ->
              Comma.Admin.run_human_command(
                actor_user,
                action,
                target_type,
                target_id,
                attrs,
                expected_confirmation,
                fn command_id ->
                  command.(actor_user, Map.put(attrs, "admin_command_id", command_id))
                end
              )

            _ ->
              {:error, :forbidden}
          end

        _ ->
          {:error, :forbidden}
      end
    end)
  end

  defp run_redeem_command(
         conn,
         action,
         rejected_target_type,
         rejected_target_id,
         human_prepare,
         ops_prepare,
         execute
       )
       when is_function(human_prepare, 3) and is_function(ops_prepare, 1) and
              is_function(execute, 1) do
    attrs = conn.body_params || %{}

    observe_admin_command(action, fn ->
      case conn.assigns[:admin_actor] do
        :ops ->
          with {:ok, command} <- ops_prepare.(attrs) do
            case execute.(command) do
              {:already_applied, value} -> {:ok, value}
              result -> result
            end
          end

        :comma_user ->
          case conn.assigns[:comma_user] do
            actor_user when is_map(actor_user) ->
              Comma.Admin.run_human_external_command(
                actor_user,
                action,
                attrs,
                rejected_target_type,
                rejected_target_id,
                human_prepare,
                fn command_id, command ->
                  command
                  |> BillingCommerce.RedeemCodeCommands.bind_admin_command(command_id)
                  |> execute.()
                end
              )

            _ ->
              {:error, :forbidden}
          end

        _ ->
          {:error, :forbidden}
      end
    end)
  end

  defp run_workspace_credit_command(conn, user_id) do
    attrs = conn.body_params || %{}

    observe_admin_command("issue_workspace_credits", fn ->
      case {conn.assigns[:admin_actor], conn.assigns[:comma_user], attrs} do
        {:comma_user, actor_user, _} when is_map(actor_user) ->
          Comma.Admin.run_human_external_command(
            actor_user,
            "issue_workspace_credits",
            attrs,
            "user",
            user_id,
            fn command_attrs, actor, contract ->
              with {:ok, target} <- Comma.Admin.get_user_workspace_credit_target(user_id) do
                BillingCommerce.ManualGrantCommands.prepare_human_issue(
                  command_attrs,
                  actor,
                  contract,
                  target
                )
              end
            end,
            fn command_id, command ->
              command
              |> BillingCommerce.ManualGrantCommands.bind_admin_command(command_id)
              |> BillingCommerce.issue_comma_admin_support_grant()
            end
          )

        {:ops, _, %{"local_dev" => true}} ->
          issue_local_dev_workspace_credit(user_id, attrs)

        _ ->
          {:error, :forbidden}
      end
    end)
  end

  defp issue_local_dev_workspace_credit(user_id, attrs) do
    case SystemsRuntime.get_env(:comma_core, :local_dev_session_ttl_seconds) do
      ttl when is_integer(ttl) and ttl > 0 ->
        issue_local_dev_workspace_credit_enabled(user_id, attrs)

      _ ->
        {:error, :forbidden}
    end
  end

  defp issue_local_dev_workspace_credit_enabled(
         user_id,
         %{"workspace_id" => workspace_id, "idempotency_key" => key}
       )
       when is_binary(workspace_id) and is_binary(key) do
    prefix = "comma-local-dev:#{workspace_id}:credits-v"

    with true <- String.starts_with?(key, prefix),
         {generation, ""} when generation > 0 <-
           Integer.parse(String.replace_prefix(key, prefix, "")),
         {:ok,
          %{"kind" => "standard", "status" => "active", "owner_user_id" => ^user_id} = workspace} <-
           Comma.Workspaces.get(workspace_id),
         account_id = workspace["billing_account_id"],
         :ok <-
           BillingCore.Accounts.verify_account(%{
             billing_account_id: account_id,
             required_surface: "comma",
             product_owner_type: "workspace",
             product_owner_id: workspace_id,
             enforce_product_owner_identity: true
           }) do
      now = SystemsClock.utc_now()
      month = Date.beginning_of_month(DateTime.to_date(now))
      expires_at = DateTime.new!(Date.shift(month, month: 1), ~T[00:00:00], "Etc/UTC")

      with {:ok, grant} <-
             BillingCore.Credits.issue_grant(%{
               repo: BillingCore.Repo,
               billing_account_id: account_id,
               idempotency_key: prefix <> Integer.to_string(generation),
               source_type: "manual_adjustment",
               source_id: "comma-local-dev-seed",
               credits: 20_000_000,
               valid_from: now,
               expires_at: expires_at
             }) do
        {:ok, %{grant: grant, idempotent: grant.idempotent}}
      end
    else
      _ -> {:error, :invalid_manual_grant}
    end
  end

  defp issue_local_dev_workspace_credit_enabled(_user_id, _attrs),
    do: {:error, :invalid_manual_grant}

  defp observe_admin_command(action, fun) do
    started = SystemsClock.monotonic_time()

    try do
      result = fun.()

      CommaProduct.Telemetry.emit_admin_command(
        action,
        admin_command_outcome(result),
        SystemsClock.monotonic_time() - started
      )

      result
    rescue
      exception ->
        CommaProduct.Telemetry.emit_admin_command(
          action,
          :error,
          SystemsClock.monotonic_time() - started
        )

        reraise exception, __STACKTRACE__
    end
  end

  defp admin_command_outcome({:error, reason})
       when reason in [
              :admin_command_already_failed,
              :admin_command_already_succeeded,
              :admin_command_in_progress,
              :admin_idempotency_key_conflict
            ],
       do: :conflict

  defp admin_command_outcome({:error, reason})
       when reason in [
              :disabled,
              :forbidden,
              :invalid_admin_confirmation,
              :invalid_admin_idempotency_key,
              :invalid_admin_reason,
              :invalid_redeem_code,
              :invalid_redeem_code_id,
              :invalid_redeem_code_type,
              :invalid_redeem_request,
              :invalid_manual_grant,
              :unsupported_admin_command,
              :invalid_workspace_agent_model,
              :invalid_workspace_agent_role,
              :invalid_oauth_client,
              :invalid_oauth_client_name,
              :reserved_oauth_client_name,
              :invalid_redirect_uri,
              :too_many_redirect_uris,
              :invalid_oauth_client_confidential,
              :invalid_oauth_client_field,
              :oauth_client_not_confidential,
              :oauth_client_not_found
            ],
       do: :rejected

  defp admin_command_outcome({:error, reason}) do
    CommaWeb.AdminHostedModelEndpoints.telemetry_outcome(reason) ||
      CommaWeb.AdminOrganizationCommands.telemetry_outcome(reason) ||
      CommaWeb.AdminWorkspaceSandboxCommands.telemetry_outcome(reason) ||
      admin_command_base_outcome(reason)
  end

  defp admin_command_outcome(_result), do: :ok

  defp admin_command_base_outcome(reason)
       when reason in [
              :admin_audit_unavailable,
              :billing_unavailable,
              :workspace_invariant,
              :workspace_agent_models_unavailable,
              :workspace_provisioning,
              :workspace_provisioning_failed,
              :workspace_unavailable,
              :model_catalog_too_large
            ],
       do: :unavailable

  defp admin_command_base_outcome(_reason), do: :error

  defp admin_reason(:ops, attrs) do
    case attrs["reason"] do
      reason when is_binary(reason) and byte_size(reason) >= 3 -> String.slice(reason, 0, 500)
      _ -> "Deployment bearer command"
    end
  end

  defp admin_reason(%{"id" => _actor_user_id}, attrs), do: String.trim(attrs["reason"])

  defp with_ops_admin(conn, fun) do
    if conn.assigns[:admin_actor] == :ops do
      fun.()
    else
      send_error(conn, 403, :forbidden)
    end
  end

  defp admin_organization_error(conn, reason) when reason in [:invalid_cursor, :invalid_filter],
    do: send_error(conn, 400, reason)

  # The always-on seats changed since the operator read them: the current
  # limit and revision, to read again.
  defp admin_organization_error(
         conn,
         {:revision_conflict, %{"limit" => limit, "revision" => rev}}
       ),
       do:
         send_json(conn, 409, %{
           error: "revision_conflict",
           always_on_limit: limit,
           always_on_revision: rev
         })

  defp admin_organization_error(conn, reason) do
    case CommaWeb.AdminOrganizationCommands.http_status(reason) do
      nil -> admin_command_error(conn, reason)
      status -> send_error(conn, status, reason)
    end
  end

  defp admin_workspace_sandbox_error(
         conn,
         {:revision_conflict, %{"limit" => limit, "revision" => rev}}
       ),
       do:
         send_json(conn, 409, %{
           error: "revision_conflict",
           always_on_limit: limit,
           always_on_revision: rev
         })

  defp admin_workspace_sandbox_error(conn, :admin_user_not_found),
    do: send_error(conn, 404, :not_found)

  defp admin_workspace_sandbox_error(conn, reason) do
    case CommaWeb.AdminWorkspaceSandboxCommands.http_status(reason) do
      nil -> admin_command_error(conn, reason)
      status -> send_error(conn, status, reason)
    end
  end

  # A refused hosted model policy names what to fix
  # (`CommaWeb.AdminHostedModelEndpoints.http_status/1`).
  defp hosted_model_error(conn, {reason, details} = error)
       when is_atom(reason) and is_map(details) do
    case CommaWeb.AdminHostedModelEndpoints.http_status(error) do
      nil -> admin_command_error(conn, reason)
      status -> send_json(conn, status, %{error: reason, details: details})
    end
  end

  defp hosted_model_error(conn, reason) do
    case CommaWeb.AdminHostedModelEndpoints.http_status(reason) do
      nil -> admin_command_error(conn, reason)
      status -> send_error(conn, status, reason)
    end
  end

  defp admin_models_result(conn, {:ok, body}) do
    conn |> put_resp_header("cache-control", "no-store") |> send_json(200, body)
  end

  defp admin_models_result(conn, {:error, reason})
       when reason in [:model_in_use, :revision_conflict, :conflict, :billing_policy_conflict],
       do: send_error(conn, 409, reason)

  defp admin_models_result(conn, {:error, reason})
       when reason in [
              :invalid_package_multiplier_override,
              :invalid_package_purchasable,
              :provider_price_not_synced,
              :invalid_multiplier_value,
              :invalid_multiplier_wildcard,
              :protected_resource_multiplier,
              :one_time_package,
              :historical_package_version,
              :invalid_input,
              :invalid_billing_policy,
              :invalid_platform_models,
              :invalid_media_settings
            ],
       do: send_error(conn, 422, reason)

  defp admin_models_result(conn, {:error, reason})
       when reason in [
              :stripe_not_configured,
              :stripe_price_update_failed,
              :hosted_model_policy_unavailable,
              :billing_policy_unavailable,
              :pricing_lookup_unavailable,
              :not_configured
            ],
       do: send_error(conn, 503, reason)

  defp admin_models_result(conn, {:error, reason}), do: admin_command_error(conn, reason)

  defp admin_command_error(conn, %Ecto.Changeset{}),
    do: send_error(conn, 400, :validation_failed)

  defp admin_command_error(conn, :not_found), do: send_error(conn, 404, :not_found)

  defp admin_command_error(conn, :oauth_client_not_found),
    do: send_error(conn, 404, :oauth_client_not_found)

  defp admin_command_error(conn, reason) when reason in [:disabled, :forbidden],
    do: send_error(conn, 403, reason)

  defp admin_command_error(conn, reason)
       when reason in [
              :admin_command_already_failed,
              :admin_command_already_succeeded,
              :admin_command_in_progress,
              :admin_idempotency_key_conflict,
              :email_pending_deletion,
              :email_taken,
              :idempotency_conflict,
              :revision_conflict
            ],
       do: send_error(conn, 409, reason)

  defp admin_command_error(conn, reason)
       when reason in [
              :billing_account_inactive,
              :billing_account_not_found,
              :billing_account_owner_mismatch,
              :billing_account_surface_mismatch,
              :package_surface_mismatch,
              :package_version_expired,
              :package_version_inactive,
              :package_version_not_yet_effective
            ],
       do: send_error(conn, 409, reason)

  defp admin_command_error(conn, reason)
       when reason in [
              :admin_audit_unavailable,
              :billing_unavailable,
              :workspace_invariant,
              :workspace_agent_models_unavailable,
              :workspace_provisioning,
              :workspace_provisioning_failed,
              :workspace_unavailable,
              :model_catalog_too_large,
              :unavailable
            ],
       do: send_error(conn, 503, reason)

  defp admin_command_error(conn, reason), do: send_error(conn, 400, reason)

  defp sandbox_limit_error(conn, :admin_user_not_found), do: send_error(conn, 404, :not_found)

  defp sandbox_limit_error(conn, {:bad_request, message}),
    do: send_json(conn, 400, %{error: message})

  defp sandbox_limit_error(conn, reason), do: admin_command_error(conn, reason)

  defp workspace_agent_models_error(conn, :not_found),
    do: send_error(conn, 404, :not_found)

  defp workspace_agent_models_error(conn, reason)
       when reason in [
              :model_catalog_too_large,
              :workspace_agent_models_unavailable,
              :workspace_invariant,
              :workspace_provisioning,
              :workspace_provisioning_failed,
              :workspace_unavailable
            ],
       do: send_error(conn, 503, reason)

  defp workspace_agent_models_error(conn, _reason),
    do: send_error(conn, 503, :workspace_agent_models_unavailable)

  defp apply_redeem_code(command) do
    BillingCommerce.RedeemCodes.apply_code(command, &BillingStripe.Checkout.retrieve_session/1)
  end

  defp redeem_command_error(conn, :team_workspace_billing_managed_by_org),
    do: send_error(conn, 403, :team_workspace_billing_managed_by_org)

  defp redeem_command_error(conn, reason)
       when reason in [
              :admin_command_already_failed,
              :admin_command_already_succeeded,
              :admin_command_in_progress,
              :admin_idempotency_key_conflict,
              :admin_audit_unavailable,
              :forbidden,
              :invalid_admin_confirmation,
              :invalid_admin_idempotency_key,
              :invalid_admin_reason,
              :unsupported_admin_command
            ],
       do: admin_command_error(conn, reason)

  defp redeem_command_error(conn, reason),
    do: send_error(conn, redeem_apply_status(reason), reason)

  defp presented_token(conn) do
    conn.assigns[:auth_token]
  end

  defp put_shared(%{"kind" => "agent_task", "id" => id} = conversation, shared),
    do: Map.put(conversation, "shared", MapSet.member?(shared, id))

  defp put_shared(conversation, _shared), do: conversation

  # What the client says it is and can do (`Comma.ClientCapabilities`).
  defp client_capabilities(conn) do
    Comma.ClientCapabilities.from_headers(
      conn |> get_req_header("x-comma-client") |> List.first(),
      conn |> get_req_header("x-comma-client-capabilities") |> List.first()
    )
  end

  # Connection flows can return a plugin after several nested operations.
  # Carry the request language on the viewer for all of them.
  defp with_plugin_user(conn, fun) do
    with_user(conn, fn user, session ->
      fun.(Map.put(user, "locale", Comma.Locale.resolve(user, conn)), session)
    end)
  end

  defp with_user(conn, fun) do
    case {conn.assigns[:comma_user], conn.assigns[:comma_session]} do
      {user, session} when is_map(user) and is_map(session) ->
        previous = Process.get(:comma_analytics_suppressed, false)
        Process.put(:comma_analytics_suppressed, "1" in get_req_header(conn, "dnt"))

        try do
          fun.(user, session)
        after
          Process.put(:comma_analytics_suppressed, previous)
        end

      _ ->
        send_error(conn, 401, :unauthorized)
    end
  end

  defp with_session_management(conn, fun) do
    with_user(conn, fn user, session ->
      case full_workspace_session(session) do
        :ok -> fun.(user, session)
        {:error, reason} -> send_error(conn, 403, reason)
      end
    end)
  end

  defp with_profile_management(conn, fun), do: with_session_management(conn, fun)

  defp team_workspace_create_available(user) do
    if Comma.TeamWorkspaces.Availability.enabled_for?(user),
      do: :ok,
      else: {:error, :team_workspaces_unavailable}
  end

  defp self_serve_team_workspace_error(conn, reason)
       when reason in [:invalid_name, :invalid_slug, :reserved_slug],
       do: send_error(conn, 422, reason)

  defp self_serve_team_workspace_error(conn, reason)
       when reason in [:invalid_idempotency_key, :invalid_params],
       do: send_error(conn, 400, reason)

  defp self_serve_team_workspace_error(conn, reason)
       when reason in [:slug_taken, :idempotency_key_conflict],
       do: send_error(conn, 409, reason)

  defp self_serve_team_workspace_error(conn, :team_workspaces_unavailable),
    do: send_error(conn, 403, :team_workspaces_unavailable)

  defp self_serve_team_workspace_error(conn, :rate_limited), do: send_rate_limited(conn, 60)

  defp self_serve_team_workspace_error(conn, :self_serve_org_limit_reached),
    do: send_error(conn, 429, :self_serve_org_limit_reached)

  defp self_serve_team_workspace_error(conn, reason)
       when reason in [
              :rate_limiter_unavailable,
              :bft_subsystem_unavailable,
              :team_workspace_provisioning_failed
            ],
       do: send_error(conn, 503, reason)

  # Account refusals keep their 403; any other failure is the service's, not the caller's.
  defp self_serve_team_workspace_error(conn, reason) do
    case CommaWeb.TeamWorkspaceAdminAuth.http_error(reason) do
      {403, :forbidden} when reason != :forbidden ->
        send_error(conn, 503, :team_workspace_create_unavailable)

      {status, code} ->
        send_error(conn, status, code)
    end
  end

  defp account_deletion_error(conn, :subscription_active),
    do: send_error(conn, 409, :subscription_active)

  # Not 401: a wrong code leaves the session that sent it signed in.
  defp account_deletion_error(conn, :invalid_verification_code),
    do: send_error(conn, 400, :invalid_verification_code)

  defp account_deletion_error(conn, :invalid_email), do: send_error(conn, 400, :invalid_email)

  defp account_deletion_error(conn, reason) when reason in [:forbidden, :not_found],
    do: send_error(conn, 403, :forbidden)

  defp account_deletion_error(conn, :bft_subsystem_unavailable),
    do: send_error(conn, 503, :bft_subsystem_unavailable)

  defp account_deletion_error(conn, _reason),
    do: send_error(conn, 503, :account_deletion_unavailable)

  # The User transfers ownership or adds an owner in these Organizations first.
  defp account_deletion_error(conn, :sole_owner_must_transfer, orgs) when is_list(orgs) do
    send_json(conn, 409, %{
      "error" => "sole_owner_must_transfer",
      "orgs" =>
        Enum.map(orgs, fn org ->
          %{"id" => org.org_id, "name" => org.org_name, "slug" => org.org_slug}
        end)
    })
  end

  defp account_deletion_error(conn, :rate_limited, retry_after),
    do: send_rate_limited(conn, retry_after)

  defp account_deletion_error(conn, _reason, retry_after),
    do: send_unavailable(conn, :email_delivery_unavailable, retry_after)

  defp send_email_change_challenge({:ok, challenge}, conn),
    do: send_json(conn, 200, Map.take(challenge, ["challenge_id", "code"]))

  defp send_email_change_challenge({:error, reason}, conn), do: email_change_error(conn, reason)

  defp send_email_change_challenge({:error, reason, retry_after}, conn),
    do: email_change_error(conn, reason, retry_after)

  # Not 401: a wrong code leaves the session that sent it signed in.
  defp email_change_error(conn, reason)
       when reason in [:invalid_verification_code, :invalid_email, :same_email],
       do: send_error(conn, 400, reason)

  defp email_change_error(conn, reason) when reason in [:email_taken, :email_changed],
    do: send_error(conn, 409, reason)

  defp email_change_error(conn, {:email_pending_deletion, scheduled_at}),
    do:
      send_json(conn, 409, %{
        error: "email_pending_deletion",
        deletion_scheduled_at: DateTime.to_iso8601(scheduled_at)
      })

  defp email_change_error(conn, reason) when reason in [:forbidden, :not_found],
    do: send_error(conn, 403, :forbidden)

  defp email_change_error(conn, _reason),
    do: send_error(conn, 503, :email_change_unavailable)

  defp email_change_error(conn, :rate_limited, retry_after),
    do: send_rate_limited(conn, retry_after)

  defp email_change_error(conn, _reason, retry_after),
    do: send_unavailable(conn, :email_delivery_unavailable, retry_after)

  defp bootstrap_error(conn, reason) when reason in [:disabled, :forbidden],
    do: send_error(conn, 403, reason)

  defp bootstrap_error(conn, :not_found), do: send_error(conn, 404, :not_found)
  defp bootstrap_error(conn, _internal_reason), do: send_error(conn, 503, :workspace_unavailable)

  defp task_panel_result(conn, {:ok, data}), do: send_json(conn, 200, %{"data" => data})

  defp task_panel_result(conn, {:error, {:bad_request, _} = reason}),
    do: comma_error(conn, reason)

  defp task_panel_result(conn, {:error, reason}), do: send_error(conn, 503, reason)

  defp synchronicity_error(conn, :team_workspace_device_enroll_forbidden),
    do: send_error(conn, 403, :team_workspace_device_enroll_forbidden)

  defp synchronicity_error(conn, :not_configured),
    do: send_error(conn, 503, :synchronicity_unavailable)

  defp synchronicity_error(conn, :workspace_not_found),
    do: send_error(conn, 404, :workspace_not_found)

  defp synchronicity_error(conn, :not_provisioned),
    do: send_error(conn, 409, :workspace_not_provisioned)

  defp synchronicity_error(conn, :owner_not_found),
    do: send_error(conn, 404, :owner_not_found)

  defp synchronicity_error(conn, :auth),
    do: send_error(conn, 502, :synchronicity_auth)

  defp synchronicity_error(conn, {:invalid, {:conflict, _reason}}),
    do: send_error(conn, 409, :device_conflict)

  defp synchronicity_error(conn, {:invalid, _reason}),
    do: send_error(conn, 400, :invalid_request)

  defp synchronicity_error(conn, {:retryable, _reason}),
    do: send_error(conn, 503, :synchronicity_unavailable)

  defp synchronicity_error(conn, _reason),
    do: send_error(conn, 502, :synchronicity_error)

  defp compute_page_options(params) do
    with true <- is_binary(params["limit"] || "50"),
         true <- is_binary(params["workload_after"] || ""),
         {limit, ""} <- Integer.parse(params["limit"] || "50"),
         true <- limit in 1..100,
         true <- byte_size(params["workload_after"] || "") <= 160 do
      {:ok,
       %{
         limit: limit,
         workload_after: params["workload_after"] || ""
       }}
    else
      _ -> {:error, :invalid}
    end
  end

  defp compute_error(conn, reason)
       when reason in [
              :authorization_changed,
              :invalid_recovery_challenge,
              :invalid_recovery_proof,
              :recovery_target_unavailable,
              :registration_not_abandonable
            ],
       do: send_error(conn, 409, reason)

  defp compute_error(conn, reason) when reason in [:original_subject_unknown],
    do: send_error(conn, 403, reason)

  defp compute_error(conn, reason)
       when reason in [
              :invalid_recovery_candidates,
              :invalid_recovery_confirmation,
              :invalid_candidate_credential
            ],
       do: send_error(conn, 400, reason)

  defp compute_error(conn, :compute_node_not_ready),
    do: send_error(conn, 409, :compute_node_not_ready)

  defp compute_error(conn, :revision_conflict),
    do: send_error(conn, 409, :revision_conflict)

  defp compute_error(conn, reason) when reason in [:invalid_name, :invalid_deletion_request],
    do: send_error(conn, 400, reason)

  defp compute_error(conn, reason)
       when reason in [
              :deletion_in_progress,
              :business_owner_required,
              :shared_allocation,
              :allocation_scope_changed,
              :update_in_progress,
              :unsupported_provider,
              :stale_generation
            ],
       do: send_error(conn, 409, reason)

  defp compute_error(conn, :already_exists), do: send_error(conn, 409, :already_exists)

  defp compute_error(conn, :capacity_unavailable),
    do: send_error(conn, 409, :capacity_unavailable)

  defp compute_error(conn, :node_offline), do: send_error(conn, 409, :node_offline)

  defp compute_error(conn, reason)
       when reason in [
              :runtime_bundle_unavailable,
              :runtime_bundle_incomplete,
              :unsupported_runtime_template,
              :runtime_template_required
            ],
       do: send_error(conn, 503, :runtime_template_unavailable)

  defp compute_error(conn, :install_delivery_unavailable),
    do: send_error(conn, 503, :install_delivery_unavailable)

  defp compute_error(conn, :unavailable), do: send_error(conn, 503, :compute_unavailable)

  defp compute_error(conn, :idempotency_conflict),
    do: send_error(conn, 409, :idempotency_conflict)

  defp compute_error(conn, :registration_not_retryable),
    do: send_error(conn, 409, :registration_not_retryable)

  defp compute_error(conn, {:operation_exists, _operation_id}),
    do: send_error(conn, 409, :registration_not_retryable)

  defp compute_error(conn, reason), do: comma_error(conn, reason)

  defp install_descriptor(conn, descriptor) do
    if descriptor.ticket do
      base = SystemsRuntime.get_env(:salix_web, :public_base_url) || request_url(conn)

      %{
        version: 1,
        registration_id: descriptor.registration.id,
        request_id: descriptor.registration.client_request_id,
        claim_url:
          URI.to_string(%{
            URI.parse(base)
            | path: "/v1/compute/agent-vmm/registrations/claim",
              query: nil,
              fragment: nil
          }),
        ticket: descriptor.ticket,
        expires_at: DateTime.to_iso8601(descriptor.expires_at)
      }
    end
  end

  defp condensed_workspace_error(conn, {:conflict, %{} = body}), do: send_json(conn, 409, body)
  defp condensed_workspace_error(conn, reason), do: task_label_error(conn, reason)

  defp task_label_error(conn, :not_found), do: send_error(conn, 404, :not_found)
  defp task_label_error(conn, {:bad_request, _message} = reason), do: comma_error(conn, reason)
  defp task_label_error(conn, {:conflict, message}), do: send_json(conn, 409, %{error: message})
  defp task_label_error(conn, reason), do: comma_error(conn, reason)

  # A station a Workspace's Tasks run on by default is one of its devices.
  defp workspace_station(user, session, workspace_id, %{
         "kind" => "station",
         "device_id" => device_id
       })
       when is_binary(device_id) do
    with {:ok, _device} <- Comma.Devices.get(user, session, workspace_id, device_id), do: :ok
  end

  defp workspace_station(_user, _session, _workspace_id, _place), do: :ok

  @tenant_config_refusals ~w(
    insufficient_role not_member not_bound inactive_bft_user guest_not_allowed
    unverified_email inactive_account team_workspace_inactive bft_subsystem_unavailable
  )a

  defp workspace_mcp_write(conn, operation) do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, snapshot} <- operation.(user, session) do
        send_json(conn, 200, snapshot)
      else
        {:error, reason} -> mcp_servers_error(conn, reason)
      end
    end)
  end

  defp mcp_servers_error(conn, reason)
       when reason in [:not_found, :forbidden, :workspace_provisioning] or
              (is_tuple(reason) and elem(reason, 0) == :bad_request),
       do: comma_error(conn, reason)

  defp mcp_servers_error(conn, reason) when reason in @tenant_config_refusals do
    {status, code} = CommaWeb.TeamWorkspaceAdminAuth.http_error(reason)
    send_error(conn, status, code)
  end

  defp mcp_servers_error(conn, _reason), do: send_error(conn, 503, :plugins_unavailable)

  defp etag_list(header), do: header |> String.split(",") |> Enum.map(&String.trim/1)

  defp comma_error(conn, :team_workspace_billing_managed_by_org),
    do: send_error(conn, 403, :team_workspace_billing_managed_by_org)

  defp comma_error(conn, :not_found), do: send_error(conn, 404, :not_found)
  defp comma_error(conn, :unauthorized), do: send_error(conn, 401, :unauthorized)

  defp comma_error(conn, :forbidden), do: send_error(conn, 403, :forbidden)

  defp comma_error(conn, :home_spaces_unavailable),
    do: send_error(conn, 403, :home_spaces_unavailable)

  defp comma_error(conn, reason)
       when reason in [
              :guest_workspace_not_supported,
              :team_workspace_not_supported,
              :workspace_suspended,
              :task_request_blocked,
              :personal_meeting_bot_disabled,
              :personal_meeting_not_supported
            ],
       do: send_error(conn, 403, reason)

  defp comma_error(conn, {:task_upload_unavailable, _name}),
    do: send_error(conn, 404, :task_upload_unavailable)

  defp comma_error(conn, :personal_meeting_concurrency_limit),
    do: send_error(conn, 429, :personal_meeting_concurrency_limit)

  defp comma_error(conn, :personal_meeting_settings_unavailable),
    do: send_error(conn, 503, :personal_meeting_settings_unavailable)

  defp comma_error(conn, reason)
       when reason in [
              :invalid_meet_url,
              :invalid_personal_meeting_settings,
              :invalid_personal_meeting_request,
              :invalid_meeting_id
            ],
       do: send_error(conn, 400, reason)

  defp comma_error(conn, :meeting_runtime_not_configured),
    do: send_error(conn, 503, :meeting_runtime_not_configured)

  defp comma_error(conn, :unsupported_leave_runtime),
    do: send_error(conn, 422, :unsupported_leave_runtime)

  defp comma_error(conn, :model_not_user_selectable),
    do: send_error(conn, 403, :model_not_user_selectable)

  # A Team Workspace chose a model its organization does not allow
  # (`Comma.TeamModelPolicy`).
  defp comma_error(conn, :model_not_allowed_by_org),
    do: send_error(conn, 403, :model_not_allowed_by_org)

  defp comma_error(conn, :workspace_provisioning), do: send_workspace_provisioning(conn)

  defp comma_error(conn, reason)
       when reason in [
              :workspace_invariant,
              :workspace_provisioning_failed,
              :workspace_unavailable
            ],
       do: send_error(conn, 503, :workspace_unavailable)

  defp comma_error(conn, {:unavailable, _internal_reason}),
    do: send_error(conn, 503, :workspace_unavailable)

  defp comma_error(conn, :budget_exhausted), do: send_error(conn, 402, :budget_exhausted)
  defp comma_error(conn, :tool_not_allowed), do: send_error(conn, 403, :tool_not_allowed)
  defp comma_error(conn, :expired), do: send_error(conn, 401, :expired)
  defp comma_error(conn, :skills_unavailable), do: send_error(conn, 503, :skills_unavailable)
  defp comma_error(conn, :plugins_unavailable), do: send_error(conn, 503, :plugins_unavailable)

  defp comma_error(conn, :plugin_credential_rejected),
    do: send_error(conn, 422, :plugin_credential_rejected)

  defp comma_error(conn, {:wrong_google_account, email}) do
    message =
      if is_binary(email) and String.trim(email) != "" do
        "Sign in with #{String.trim(email)} to reconnect this Google Colab account, or remove the plugin first to switch accounts."
      else
        "Sign in with the connected Google account to reconnect Google Colab, or remove the plugin first to switch accounts."
      end

    send_json(conn, 422, %{
      error: "wrong_google_account",
      code: "wrong_google_account",
      message: message
    })
  end

  defp comma_error(conn, :colab_account_in_use) do
    send_json(conn, 409, %{
      error: "colab_account_in_use",
      code: "colab_account_in_use",
      message:
        "Active or unconfirmed Google Colab VMs are still running. Stop them first, or reconnect the same Google account if your authorization expired."
    })
  end

  defp comma_error(conn, reason)
       when reason in [
              :colab_account_draining,
              :single_account_limit_reached,
              :oauth_exchange_in_progress,
              :attempt_invalidated,
              :scope_retired
            ],
       do: send_error(conn, 409, reason)

  defp comma_error(conn, reason) when reason in [:already_connected, :conflict] do
    send_json(conn, 409, %{
      error: Atom.to_string(reason),
      code: Atom.to_string(reason),
      message: "Connection state changed concurrently. Refresh and try again."
    })
  end

  defp comma_error(conn, :platform_unavailable),
    do: send_error(conn, 503, :platform_unavailable)

  defp comma_error(conn, :plugin_connection_unavailable),
    do: send_error(conn, 503, :plugin_connection_unavailable)

  defp comma_error(conn, :rate_limited), do: send_error(conn, 429, :rate_limited)
  defp comma_error(conn, :file_required), do: send_error(conn, 400, :file_required)

  defp comma_error(conn, :unsupported_file_type),
    do: send_error(conn, 415, :unsupported_file_type)

  defp comma_error(conn, :file_too_large), do: send_error(conn, 413, :file_too_large)
  defp comma_error(conn, :upload_incomplete), do: send_error(conn, 400, :upload_incomplete)
  defp comma_error(conn, {:bad_request, message}), do: send_json(conn, 400, %{error: message})
  defp comma_error(conn, {:forbidden, message}), do: send_json(conn, 403, %{error: message})

  defp comma_error(conn, :stable_device_unavailable),
    do: send_error(conn, 403, :stable_device_unavailable)

  defp comma_error(conn, :station_install_unavailable),
    do: send_error(conn, 503, :station_install_unavailable)

  defp comma_error(conn, {:conflict, _message}), do: send_error(conn, 409, :conflict)
  defp comma_error(conn, :exists), do: send_error(conn, 409, :exists)

  defp comma_error(conn, :device_stop_unconfirmed),
    do: send_error(conn, 409, :device_stop_unconfirmed)

  defp comma_error(conn, :runtime_model_pinned),
    do: send_error(conn, 409, :runtime_model_pinned)

  defp comma_error(conn, :unsupported_for_kind), do: send_error(conn, 409, :unsupported_for_kind)

  defp comma_error(conn, {:unsupported_for_kind, kind, operation}) do
    send_json(conn, 409, %{
      error: "unsupported_for_kind",
      code: "unsupported_for_kind",
      kind: kind,
      operation: operation
    })
  end

  defp comma_error(conn, :stripe_customer_not_linked),
    do: send_error(conn, 409, :stripe_customer_not_linked)

  defp comma_error(conn, reason)
       when reason in [
              :subscription_active_elsewhere,
              :subscription_already_exists,
              :subscription_checkout_pending
            ],
       do: send_error(conn, 409, reason)

  defp comma_error(conn, :stripe_price_not_synced),
    do: send_error(conn, 409, :stripe_price_not_synced)

  defp comma_error(conn, {:task_model_selection_failed, message}),
    do: task_model_selection_error(conn, message)

  defp comma_error(conn, reason), do: send_error(conn, 400, reason)

  defp task_model_selection_error(conn, message) do
    {status, body} = CommaWeb.BillingErrors.task_model_selection_response(message)
    send_json(conn, status, body)
  end

  defp telegram_integration_error(conn, reason) when reason in [:not_found, :forbidden],
    do: comma_error(conn, reason)

  defp telegram_integration_error(conn, reason)
       when reason in [:telegram_unavailable, :telegram_oidc_unavailable],
       do: send_error(conn, 503, reason)

  defp telegram_integration_error(conn, :invalid_telegram_claim),
    do: send_error(conn, 400, :invalid_telegram_claim)

  defp telegram_integration_error(conn, :invalid_telegram_connection_attempt),
    do: send_error(conn, 400, :invalid_telegram_connection_attempt)

  defp telegram_integration_error(conn, :telegram_link_busy),
    do: send_error(conn, 409, :telegram_link_busy)

  defp telegram_integration_error(conn, _reason),
    do: send_error(conn, 502, :telegram_integration_unavailable)

  defp linear_integration_error(conn, reason) when reason in [:not_found, :forbidden],
    do: comma_error(conn, reason)

  defp linear_integration_error(conn, :linear_agent_unavailable),
    do: send_error(conn, 503, :linear_agent_unavailable)

  defp linear_integration_error(conn, :bft_subsystem_unavailable),
    do: send_error(conn, 503, :bft_subsystem_unavailable)

  defp linear_integration_error(conn, :invalid_linear_install_attempt),
    do: send_error(conn, 400, :invalid_linear_install_attempt)

  defp linear_integration_error(conn, :linear_organization_mismatch),
    do: send_error(conn, 400, :linear_organization_mismatch)

  defp linear_integration_error(conn, {:bad_request, _message} = reason),
    do: comma_error(conn, reason)

  defp linear_integration_error(conn, _reason),
    do: send_error(conn, 502, :linear_integration_unavailable)

  defp wechat_result(conn, result, status \\ 200)

  defp wechat_result(conn, {:ok, result}, status),
    do: conn |> put_resp_header("cache-control", "no-store") |> send_json(status, result)

  defp wechat_result(conn, {:error, reason}, _status) when reason in [:not_found, :forbidden],
    do: comma_error(conn, reason)

  defp wechat_result(conn, {:error, reason}, _status)
       when reason in [
              :invalid_wechat_connection_attempt,
              :invalid_wechat_verification_code,
              :wechat_login_expired
            ],
       do: send_error(conn, 400, reason)

  defp wechat_result(conn, {:error, :wechat_link_busy}, _status),
    do: send_error(conn, 409, :wechat_link_busy)

  defp wechat_result(conn, {:error, {:bad_request, _}}, _status),
    do: send_error(conn, 409, :wechat_already_connected)

  defp wechat_result(conn, {:error, _}, _status),
    do: send_error(conn, 502, :wechat_integration_unavailable)

  defp imessage_integration_error(conn, reason) when reason in [:not_found, :forbidden],
    do: comma_error(conn, reason)

  defp imessage_integration_error(conn, reason)
       when reason in [:imessage_unavailable],
       do: send_error(conn, 503, reason)

  defp imessage_integration_error(conn, :invalid_imessage_claim),
    do: send_error(conn, 400, :invalid_imessage_claim)

  defp imessage_integration_error(conn, :invalid_imessage_connection_attempt),
    do: send_error(conn, 400, :invalid_imessage_connection_attempt)

  defp imessage_integration_error(conn, :imessage_link_busy),
    do: send_error(conn, 409, :imessage_link_busy)

  defp imessage_integration_error(conn, :invalid_imessage_handle),
    do: send_error(conn, 400, :invalid_imessage_handle)

  defp imessage_integration_error(conn, :imessage_handle_required),
    do: send_error(conn, 409, :imessage_handle_required)

  defp imessage_integration_error(conn, :imessage_capacity_reached),
    do: send_error(conn, 409, :imessage_capacity_reached)

  defp imessage_integration_error(conn, _reason),
    do: send_error(conn, 502, :imessage_integration_unavailable)

  defp line_integration_error(conn, reason) when reason in [:not_found, :forbidden],
    do: comma_error(conn, reason)

  defp line_integration_error(conn, :line_unavailable),
    do: send_error(conn, 503, :line_unavailable)

  defp line_integration_error(conn, :line_link_busy),
    do: send_error(conn, 409, :line_link_busy)

  defp line_integration_error(conn, _reason),
    do: send_error(conn, 502, :line_integration_unavailable)

  # The bytes arrive as the control plane sends them. A download that breaks
  # after the headers can only end the response early.
  defp send_drive_file(conn, stream) do
    conn =
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("content-type", "application/octet-stream")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> send_chunked(200)

    try do
      Enum.reduce_while(stream, conn, fn bytes, conn ->
        case chunk(conn, bytes) do
          {:ok, conn} -> {:cont, conn}
          {:error, _closed} -> {:halt, conn}
        end
      end)
    rescue
      _error -> conn
    end
  end

  # Drive refusals cross `/v1` only as these codes; the binding's own reasons
  # can name its org, network or key.
  defp drive_error(conn, :invalid_path), do: send_error(conn, 400, :invalid_drive_path)
  defp drive_error(conn, :not_found), do: send_error(conn, 404, :not_found)

  # The control plane refused the path itself, such as a directory read as a file.
  defp drive_error(conn, {:invalid, {:bad_request, _code}}),
    do: send_error(conn, 400, :invalid_drive_path)

  defp drive_error(conn, reason)
       when reason in [
              :drive_not_configured,
              :not_configured,
              :missing_group_id,
              :browse_disabled,
              :hosting_disabled,
              :no_device_attached,
              :no_cloud_attached
            ],
       do: send_error(conn, 409, :drive_unavailable)

  defp drive_error(conn, _reason), do: send_error(conn, 503, :drive_unreachable)

  defp group_file_read_error(conn, :not_found), do: send_error(conn, 404, :not_found)

  defp group_file_read_error(conn, _internal_reason),
    do: send_error(conn, 503, :workspace_unavailable)

  defp log_conversation_send_conflict(group_id, conversation_id, body_params, reason)
       when reason == :idempotency_conflict or
              (is_tuple(reason) and elem(reason, 0) == :conflict) do
    client_request_id =
      case body_params["client_request_id"] do
        id when is_binary(id) and id != "" -> id
        _ -> nil
      end

    detail =
      case reason do
        {:conflict, internal_message} when is_binary(internal_message) -> internal_message
        other -> inspect(other)
      end

    Logger.warning(
      "conversation message send conflict group_id=#{group_id} conversation_id=#{conversation_id} client_request_id=#{inspect(client_request_id)} reason=#{detail}"
    )
  end

  defp log_conversation_send_conflict(_group_id, _conversation_id, _body_params, _reason), do: :ok

  # Salix/storage failures may contain canonical Group, Conversation, Message,
  # participant, or object-store keys. Only explicitly enumerated product
  # errors may cross this boundary; arbitrary atoms, binaries and tuples fail
  # closed so no internal reason text can become a `/v1` response.
  defp conversation_error(conn, :point_to_ask_unavailable),
    do: send_error(conn, 403, :point_to_ask_unavailable)

  defp conversation_error(conn, :invalid_task_labels),
    do: send_error(conn, 400, :invalid_task_labels)

  defp conversation_error(conn, {:task_upload_over_limit, limit}) when is_integer(limit),
    do: comma_error(conn, {:bad_request, "A Task Message can attach at most #{limit} uploads."})

  defp conversation_error(conn, {:task_upload_unavailable, name})
       when is_binary(name) and byte_size(name) <= 255,
       do:
         comma_error(
           conn,
           {:bad_request, "Cannot read uploaded file #{name}. Retry or attach it again."}
         )

  defp conversation_error(conn, {:bad_request, "invalid conversation cursor"} = reason),
    do: comma_error(conn, reason)

  defp conversation_error(conn, {:bad_request, message} = reason)
       when message in [
              "At most 50 ids are allowed",
              "ids must contain strings",
              "Invalid archive filter",
              "Invalid quick chat message",
              "Unknown message type",
              "Task and positive expected_updated_at are required",
              "expected_updated_at must be a positive integer",
              "runs_on is required",
              "q is required",
              "q must contain at least 1 character",
              "q must contain at most 128 characters",
              "q contains an unsupported null character",
              "limit must be between 1 and 50",
              "invalid search parameters",
              "limit must be a positive integer",
              "before must be a positive integer",
              "after must be a positive integer",
              "around must be a positive integer",
              "at most one of before, after, around is allowed",
              "view must be activity",
              "scope must be main or all",
              "unsupported_for_kind",
              "threads are only supported on user_chat conversations",
              "invalid cursor",
              "unsupported platform filter",
              "invalid root_message_id",
              "root_message_id is required",
              "root_message_id must be a thread root",
              "read_seq (non-negative integer) or unread: true is required",
              "muted must be a boolean",
              "up_to_seq must be a non-negative integer",
              "unread_only must be true or false",
              "include_muted must be true or false",
              "message is required",
              "a Task together is not shared publicly"
            ],
       do: comma_error(conn, reason)

  # A refused answer to a question card names what to fix; the card shows it.
  defp conversation_error(conn, {:bad_request, message} = reason) when is_binary(message) do
    if SalixIM.ConversationQuestion.answer_error?(message),
      do: comma_error(conn, reason),
      else: send_error(conn, 503, :conversation_unavailable)
  end

  # The place or model a Task was to run on now is not usable: `reason` for
  # clients to word, `message` for those that do not know it.
  defp conversation_error(conn, {:task_run_refused, reason, message}),
    do:
      send_json(conn, 422, %{
        error: "task_run_refused",
        code: "task_run_refused",
        reason: to_string(reason),
        message: message
      })

  defp conversation_error(conn, :invalid_cursor),
    do: send_error(conn, 400, :invalid_cursor)

  defp conversation_error(conn, :invalid_task_files_query),
    do: send_error(conn, 400, :invalid_task_files_query)

  defp conversation_error(conn, :invalid_task_feed_query),
    do: send_error(conn, 400, :invalid_task_feed_query)

  # Reads open once the backfill has indexed the files of older Messages.
  defp conversation_error(conn, :task_files_indexing),
    do: send_error(conn, 503, :task_files_indexing)

  defp conversation_error(conn, :question_state_indexing),
    do: send_error(conn, 503, :question_state_indexing)

  defp conversation_error(conn, :idempotency_conflict),
    do: send_error(conn, 409, :idempotency_conflict)

  defp conversation_error(conn, {:conflict, _internal_message} = reason),
    do: comma_error(conn, reason)

  defp conversation_error(conn, {:pin_collection_over_limit, _limit}),
    do: send_error(conn, 409, :pin_collection_over_limit)

  defp conversation_error(conn, reason)
       when reason in [:invalid_task_order, :invalid_task_order_bucket],
       do: send_error(conn, 400, reason)

  defp conversation_error(conn, {:task_order_over_limit, _limit}),
    do: send_error(conn, 400, :invalid_task_order)

  defp conversation_error(conn, {:task_order_bucket_limit, _limit}),
    do: send_error(conn, 409, :task_order_bucket_limit)

  defp conversation_error(conn, {:unsupported_for_kind, kind, operation} = reason)
       when kind in ["user_chat", "agent_task"] and
              operation in ["patch", "cancel", "events", "accept", "status", "pin", "unpin"],
       do: comma_error(conn, reason)

  defp conversation_error(conn, {:billing_unavailable, decision}) do
    availability = SalixAgent.BillingAvailability.error(decision)

    body =
      %{
        error: "billing_unavailable",
        reason: conversation_billing_reason(decision)
      }
      |> then(fn map ->
        case availability["exhaustion_scope"] do
          scope when is_binary(scope) and scope != "" -> Map.put(map, :exhaustion_scope, scope)
          _ -> map
        end
      end)
      |> then(fn map ->
        case availability["workspace_id"] do
          ws_id when is_binary(ws_id) and ws_id != "" -> Map.put(map, :workspace_id, ws_id)
          _ -> map
        end
      end)

    send_json(conn, 402, body)
  end

  defp conversation_error(conn, {:task_model_selection_failed, message}),
    do: task_model_selection_error(conn, message)

  defp conversation_error(conn, :workspace_provisioning),
    do: send_workspace_provisioning(conn)

  defp conversation_error(conn, reason)
       when reason in [:workspace_invariant, :workspace_provisioning_failed],
       do: send_error(conn, 503, :workspace_unavailable)

  defp conversation_error(conn, reason) when reason in @conversation_public_error_reasons,
    do: comma_error(conn, reason)

  defp conversation_error(conn, reason) when reason in @conversation_unavailable_reasons,
    do: send_error(conn, 503, :conversation_unavailable)

  defp conversation_error(conn, reason)
       when reason in [
              :mail_source_changed,
              :mail_source_handled,
              :mail_request_conflict,
              :mail_operation_pending,
              :mail_tracking_capacity,
              :mail_monitor_capacity
            ],
       do: send_error(conn, 409, reason)

  defp conversation_error(conn, reason)
       when reason in [:invalid_mail_action, :invalid_mail_source, :mail_request_id_required],
       do: send_error(conn, 400, reason)

  defp conversation_error(conn, :mail_source_not_found),
    do: send_error(conn, 404, :mail_source_not_found)

  defp conversation_error(conn, _internal_reason),
    do: send_error(conn, 503, :conversation_unavailable)

  defp conversation_billing_reason(%{reason: reason})
       when reason in @conversation_public_billing_reasons,
       do: reason

  defp conversation_billing_reason(_decision), do: "billing_unavailable"

  defp stripe_webhook_error(conn, :stripe_webhook_not_configured),
    do: send_error(conn, 503, :stripe_webhook_not_configured)

  defp stripe_webhook_error(conn, reason)
       when reason in [:invalid_signature, :invalid_signature_header, :stale_signature],
       do: send_error(conn, 400, reason)

  defp stripe_webhook_error(conn, _reason), do: send_error(conn, 500, :stripe_webhook_failed)

  defp extract_upload(%{"file" => %Plug.Upload{path: path, filename: filename}})
       when is_binary(path) do
    case File.read(path) do
      {:ok, binary} -> {:ok, %{filename: filename, binary: binary}}
      {:error, _reason} -> {:error, {:bad_request, "unreadable_upload"}}
    end
  end

  defp extract_upload(_params), do: {:error, :file_required}

  # The size is a query parameter rather than `content-length`: a client that
  # streams the body from disk sends it chunked.
  defp stream_upload_head(conn) do
    name = conn.query_params["name"]

    with ["application/octet-stream" <> _] <- Plug.Conn.get_req_header(conn, "content-type"),
         size when is_binary(size) <- conn.query_params["size"],
         {size, ""} <- Integer.parse(size),
         true <- is_binary(name) and String.trim(name) != "" and byte_size(name) <= 255 do
      {:ok, name, size}
    else
      _ -> {:error, :file_required}
    end
  end

  # One part of an upload, whole: a body longer than a part is refused.
  defp read_upload_part(conn) do
    case Plug.Conn.read_body(conn,
           length: SalixStore.Blob.upload_part_size() + 1,
           read_length: 1_048_576,
           read_timeout: 60_000
         ) do
      {:ok, body, conn} -> {:ok, body, conn}
      {:more, _partial, _conn} -> {:error, :file_too_large}
      {:error, _reason} -> {:error, :upload_incomplete}
    end
  end

  defp org_drive_upload_body(key) do
    Stream.resource(
      fn -> :more end,
      fn
        :done ->
          {:halt, :done}

        :more ->
          case Plug.Conn.read_body(Process.get(key),
                 length: 1_048_576,
                 read_length: 1_048_576,
                 read_timeout: 60_000
               ) do
            {:ok, chunk, conn} ->
              Process.put(key, conn)
              {[chunk], :done}

            {:more, chunk, conn} ->
              Process.put(key, conn)
              {[chunk], :more}

            {:error, _reason} ->
              {[{:error, :upload_incomplete}], :done}
          end
      end,
      fn _ -> :ok end
    )
  end

  # Read where the body is stored, in this request's process: the connection
  # each read returns is kept under `key` for the next read and the answer.
  defp upload_body(key) do
    Stream.resource(
      fn -> :more end,
      fn
        :done ->
          {:halt, :done}

        :more ->
          case Plug.Conn.read_body(Process.get(key),
                 length: 1_048_576,
                 read_length: 1_048_576,
                 read_timeout: 60_000
               ) do
            {:ok, chunk, conn} ->
              Process.put(key, conn)
              {[chunk], :done}

            {:more, chunk, conn} ->
              Process.put(key, conn)
              {[chunk], :more}

            {:error, reason} ->
              raise ArgumentError, "upload body unreadable: #{inspect(reason)}"
          end
      end,
      fn _ -> :ok end
    )
  end

  # Minting a Connector credential requires `:local_computers`; revoking stays open.
  defp create_workspace_connector_token(conn, user, session, workspace_id, attrs, station_origin) do
    with :ok <- full_workspace_session(session),
         {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
         {:ok, workspace} <- Comma.Salix.Client.impl().resolve_workspace_scope(workspace),
         {:ok, token} <-
           mint_workspace_connector_locked(workspace, user, session, attrs, station_origin) do
      {:ok, token}
    end
  end

  defp mint_workspace_connector_locked(
         %{"kind" => "team"} = workspace,
         user,
         session,
         attrs,
         origin
       ) do
    Comma.TeamWorkspaces.with_active_team_connector_lock(
      workspace["default_group_id"],
      workspace["id"],
      user["id"],
      fn locked_ws ->
        mint_workspace_connector(
          Map.put(workspace, "binding_version", locked_ws.binding_version),
          user,
          attrs,
          origin
        )
      end,
      session: session
    )
  end

  defp mint_workspace_connector_locked(workspace, user, _session, attrs, origin) do
    mint_workspace_connector(workspace, user, attrs, origin)
  end

  defp mint_workspace_connector(workspace, user, %{"installation" => true} = attrs, origin) do
    token_attrs = connector_token_attrs(attrs, workspace, user)

    SalixEnv.DeviceInstall.create_token_command(
      workspace["salix_tenant_id"],
      workspace["default_group_id"],
      Map.put_new(token_attrs, "name", token_attrs["default_name"]),
      origin: origin
    )
  end

  defp mint_workspace_connector(workspace, user, attrs, _origin) do
    SalixEnv.ConnectorTokens.create_group_connector_token(
      workspace["default_group_id"],
      workspace["salix_tenant_id"],
      connector_token_attrs(attrs, workspace, user)
    )
  end

  defp public_connector_token(token) do
    Map.drop(token, ["tenant_id", "group_id", "token_hash"])
  end

  # Same admission as the connector token: a full (not restricted) session,
  # the workspace authorized for this user, and the Salix scope resolved
  # in-process. The Salix ids never leave this endpoint.
  defp with_router_api_keys(conn, workspace_id, status \\ 200, operation) do
    with_group_api_keys(conn, workspace_id, status, operation, &public_router_api_keys/1)
  end

  defp with_external_api_keys(conn, workspace_id, status \\ 200, operation) do
    with_group_api_keys(conn, workspace_id, status, operation, &public_external_api_keys/1)
  end

  defp with_group_api_keys(conn, workspace_id, status, operation, public) do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, workspace} <- Comma.Salix.Client.impl().resolve_workspace_scope(workspace),
           {:ok, result} <- operation.(workspace, user) do
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(status, public.(result))
      else
        {:error, :unavailable} -> send_error(conn, 503, :unavailable)
        {:error, reason} -> comma_error(conn, reason)
      end
    end)
  end

  defp public_router_api_keys(keys) when is_list(keys),
    do: Enum.map(keys, &public_router_api_keys/1)

  # Each key carries the URL an external service posts to, built on the
  # externally reachable Salix base. The URL path names the Salix group id; the
  # key record's own tenant id, group id and hash are dropped.
  defp public_router_api_keys(%{"group_id" => group_id} = key) do
    key
    |> Map.put("post_message_url", router_post_message_url(group_id))
    |> Map.drop(["tenant_id", "group_id", "key_hash"])
  end

  defp public_router_api_keys(%{} = result),
    do: Map.drop(result, ["tenant_id", "group_id", "key_hash"])

  # Each key carries the base URL that an OpenAI or Anthropic client uses with it.
  defp public_external_api_keys(keys) when is_list(keys),
    do: Enum.map(keys, &public_external_api_keys/1)

  defp public_external_api_keys(%{"key_id" => _} = key) do
    key
    |> Map.put("base_url", SalixWeb.ExternalAPI.base_url())
    |> Map.drop(["tenant_id", "group_id", "key_hash"])
  end

  defp public_external_api_keys(%{} = result), do: result

  defp router_post_message_url(group_id), do: Salix.App.RouterInbox.post_message_url(group_id)

  defp router_api_key_attrs(attrs) when is_map(attrs),
    do: Map.take(attrs, ["name", "status", "expires_at"])

  defp router_api_key_attrs(_attrs), do: %{}

  # Same admission as the inbound keys. Each key carries the voice URLs a
  # client connects to; their path names the Salix group id, which the Salix
  # voice routes require. The key record's own ids and hash are dropped.
  defp with_voice_api_keys(conn, workspace_id, status \\ 200, operation) do
    with_workspace_voice(conn, workspace_id, status, operation, &public_voice_api_keys/1)
  end

  defp with_voice_numbers(conn, workspace_id, operation) do
    with_workspace_voice(conn, workspace_id, 200, operation, &public_voice_numbers/1)
  end

  # A Team Workspace has no Voice Call (owner decision, 2026-12-01): every voice
  # route answers it 403 `forbidden`, as the Signal routes do.
  defp with_workspace_voice(conn, workspace_id, status, operation, project) do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, workspace} <- Comma.Salix.Client.impl().resolve_workspace_scope(workspace),
           {:ok, result} <- operation.(workspace, user) do
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(status, project.(result))
      else
        {:error, reason} -> voice_error(conn, reason)
      end
    end)
  end

  defp with_workspace_signal(conn, workspace_id, operation) do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, workspace} <- Comma.Salix.Client.impl().resolve_workspace_scope(workspace),
           {:ok, result} <- operation.(workspace, user) do
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(200, public_signal(result))
      else
        {:error, reason} -> signal_error(conn, reason)
      end
    end)
  end

  # Salix tenant, Group, connect and account IDs stay inside Comma's API.
  defp public_signal(view) when is_map(view) do
    view
    |> Map.take(~w(account bindings pending_claims claim override platform effective))
    |> Map.new(fn
      {key, %{} = account} when key in ~w(account override platform effective) ->
        {key, Map.take(account, ~w(e164 state scope))}

      {"bindings", bindings} ->
        {"bindings",
         Enum.map(bindings, &Map.take(&1, ~w(binding_id kind peer display_name bound_at number)))}

      {"pending_claims", claims} ->
        {"pending_claims", Enum.map(claims, &Map.take(&1, ~w(claim_id expires_at)))}

      {"claim", %{} = claim} ->
        {"claim", Map.take(claim, ~w(claim_id code command number expires_at))}

      other ->
        other
    end)
  end

  defp with_workspace_tailnet(conn, workspace_id, operation) do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, workspace} <- Comma.Salix.Client.impl().resolve_workspace_scope(workspace),
           {:ok, result} <- operation.(workspace, user) do
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(200, public_tailnet(result))
      else
        {:error, reason} -> tailnet_error(conn, reason)
      end
    end)
  end

  # Salix node, lease and actor details stay inside Comma's API.
  defp public_tailnet(%{"peers" => peers} = page),
    do: %{"tailnet" => page["tailnet"], "peers" => peers, "next" => page["next"] || 0}

  defp public_tailnet(status), do: Map.drop(status, ["owner", "updated_by", "status_updated_at"])

  defp tailnet_error(conn, reason)
       when reason in [:invalid_tags, :invalid_accept_routes, :invalid_expected_tailnet],
       do: send_error(conn, 422, reason)

  defp tailnet_error(conn, %{"code" => code, "message" => message})
       when code in ["tailnet_not_configured", "tailnet_needs_login"],
       do: send_json(conn, 409, %{error: code, message: message})

  defp tailnet_error(conn, %{"code" => code, "message" => message}),
    do: send_json(conn, 503, %{error: code, message: message})

  defp tailnet_error(conn, {:tailnet_config_unavailable, _reason}),
    do: send_error(conn, 503, :tailnet_unavailable)

  defp tailnet_error(conn, reason), do: comma_error(conn, reason)

  defp signal_number_param(%{"number" => number}) when is_binary(number), do: String.trim(number)
  defp signal_number_param(_attrs), do: ""

  defp signal_error(conn, reason) do
    case reason do
      reason when reason in [:not_found, :admin_user_not_found] ->
        send_error(conn, 404, :not_found)

      {:bad_request, _message} ->
        comma_error(conn, reason)

      reason when is_atom(reason) ->
        case Salix.Control.Signal.http_error(reason) do
          {503, "unavailable"} -> comma_error(conn, reason)
          {status, error} -> send_json(conn, status, %{"error" => error})
        end

      _ ->
        {status, error} = Salix.Control.Signal.http_error(reason)
        send_json(conn, status, %{"error" => error})
    end
  end

  defp voice_error(conn, :voice_number_in_use), do: send_error(conn, 409, :voice_number_in_use)
  defp voice_error(conn, :rate_limited), do: send_error(conn, 429, :rate_limited)
  defp voice_error(conn, :invalid_code), do: send_error(conn, 422, :invalid_code)
  defp voice_error(conn, :not_configured), do: send_error(conn, 503, :voice_not_configured)
  defp voice_error(conn, :unavailable), do: send_error(conn, 503, :unavailable)
  defp voice_error(conn, {:unavailable, _message}), do: send_error(conn, 503, :unavailable)
  defp voice_error(conn, reason), do: comma_error(conn, reason)

  defp public_voice_api_keys(keys) when is_list(keys),
    do: Enum.map(keys, &public_voice_api_keys/1)

  defp public_voice_api_keys(%{"group_id" => group_id} = key) do
    key
    |> Map.merge(Map.take(voice_urls(group_id), ["sessions_url", "readiness_url"]))
    |> Map.drop(["tenant_id", "group_id", "key_hash"])
  end

  defp public_voice_api_keys(%{} = result),
    do: Map.drop(result, ["tenant_id", "group_id", "key_hash"])

  defp voice_urls(group_id), do: Salix.Control.VoiceNumbers.voice_urls(group_id)

  # An explicit allowlist: the Salix status also carries the connect record
  # and the group id, and a number binding holds its PIN hash.
  defp public_voice_numbers(%{"numbers" => numbers} = status) do
    urls = if is_map(status["urls"]), do: status["urls"], else: %{}
    readiness = if is_map(status["readiness"]), do: status["readiness"], else: %{}
    call_readiness = if is_map(status["call_readiness"]), do: status["call_readiness"], else: %{}

    %{
      "lines" => Enum.filter(List.wrap(status["lines"]), &is_binary/1),
      "numbers" => numbers |> List.wrap() |> Enum.map(&public_voice_number/1),
      "readiness" => %{
        "ready" => readiness["ready"] == true,
        "reason" => readiness["reason"]
      },
      "call_readiness" => %{
        "ready" => call_readiness["ready"] == true,
        "reason" => call_readiness["reason"]
      },
      "sessions_url" => urls["sessions_url"],
      "readiness_url" => urls["readiness_url"],
      "preferences" => public_voice_preferences(status["preferences"]),
      "voices" => Enum.filter(List.wrap(status["voices"]), &is_binary/1)
    }
  end

  defp public_voice_numbers(%{} = result),
    do: Map.take(result, ["e164", "line", "status", "expires_at"])

  # The custom voice's provider id stays in Salix.
  defp public_voice_preferences(%{} = prefs) do
    custom = prefs["custom_voice"]

    %{
      "voice" => prefs["voice"],
      "custom_voice" => if(is_map(custom), do: public_custom_voice(custom)),
      "router_calls" => prefs["router_calls"] != false
    }
  end

  defp public_voice_preferences(_prefs),
    do: %{"voice" => nil, "custom_voice" => nil, "router_calls" => true}

  # The provider's voice ID stays inside; `sample_key`, made from it, names
  # the voice's samples a client keeps (a new voice, a new key).
  defp public_custom_voice(custom) do
    key =
      if is_binary(custom["id"]),
        do:
          :crypto.hash(:sha256, custom["id"]) |> Base.encode16(case: :lower) |> binary_part(0, 16)

    custom |> Map.take(["name", "description"]) |> Map.put("sample_key", key)
  end

  defp public_voice_number(number) do
    locked_until = number["pin_locked_until"]

    %{
      "e164" => number["e164"],
      "carrier" => number["carrier"],
      "line" => number["line"],
      "verified_at" => number["verified_at"],
      "pin_set" => number["pin_configured"] == true or number["pin_set"] == true,
      "pin_locked_until" => locked_until,
      "status" => if(is_integer(locked_until), do: "locked", else: "verified")
    }
  end

  defp voice_number_attrs(attrs, fields) when is_map(attrs), do: Map.take(attrs, fields)
  defp voice_number_attrs(_attrs, _fields), do: %{}

  # A member's own LLM subscriptions and API keys stay out of a Team Workspace:
  # its models come from the organization.
  defp with_subscription_accounts(conn, workspace_id, operation) do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, result} <- operation.(workspace) do
        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_json(200, result || %{"deleted" => true})
      else
        {:error, reason} when reason in [:conflict, :reset_in_progress] ->
          send_error(conn, 409, reason)

        {:error, reason} when reason in [:not_configured, :unavailable, :reset_pending] ->
          send_error(conn, 503, reason)

        {:error, reason} when is_atom(reason) ->
          comma_error(conn, reason)

        {:error, _} ->
          send_error(conn, 503, :unavailable)
      end
    end)
  end

  defp with_device_secrets(conn, workspace_id, operation) do
    with_user(conn, fn user, session ->
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, result} <- operation.(workspace["default_group_id"]) do
        conn |> put_resp_header("cache-control", "no-store") |> send_json(200, result)
      else
        {:error, reason} when reason in [:not_found, :forbidden] -> comma_error(conn, reason)
        {:error, _} -> send_error(conn, 503, :unavailable)
      end
    end)
  end

  defp authorize_workspace_route(conn, user, session, workspace_id) do
    Workspaces.authorize_capability(
      user,
      session,
      workspace_id,
      conn.private[:workspace_capability]
    )
  end

  defp full_workspace_session(%{"restricted" => true}), do: {:error, :forbidden}
  defp full_workspace_session(_session), do: :ok

  defp send_conversation_attachment(
         conn,
         user,
         session,
         group_id,
         conversation_id,
         message_id,
         index
       ) do
    with :ok <- authorize_task_attachment_session(user, session, group_id, conversation_id),
         {:ok, group_scope} <- Comma.Workspaces.authorize_group(user, session, group_id),
         {:ok, index} <- Comma.ConversationAttachments.parse_index(index) do
      with {:ok, attachment} <-
             Comma.ConversationAttachments.open(group_scope, conversation_id, message_id, index),
           {:ok, conn} <-
             conn
             |> put_resp_header("cache-control", "private, no-store")
             |> CommaWeb.AttachmentDownload.send(attachment) do
        conn
      else
        {:error, reason} -> group_file_read_error(conn, reason)
      end
    else
      {:error, reason} -> comma_error(conn, reason)
    end
  end

  # A member reads an attachment of a message of their one Task, and only
  # while they are in it (`Comma.Collaborations.authorize_member/4`).
  defp open_member_attachment(user, session, group_id, task_id, message_id, index) do
    with {:ok, workspace} <- member_scope(user, session, group_id, task_id),
         {:ok, index} <- Comma.ConversationAttachments.parse_index(index) do
      Comma.ConversationAttachments.open(workspace, task_id, message_id, index)
    end
  end

  # A Task together's host or one of its members; anyone else finds nothing.
  defp task_files_scope(user, session, group_id, task_id) do
    case Comma.Collaborations.task_scope(user, session, group_id, task_id) do
      {:ok, workspace} -> {:ok, workspace}
      {:error, _reason} -> {:error, :not_found}
    end
  end

  # The most one Task together file holds.
  @task_file_max_bytes 25 * 1024 * 1024

  defp read_task_file_body(conn) do
    case Plug.Conn.read_body(conn,
           length: @task_file_max_bytes + 1,
           read_length: 1_048_576,
           read_timeout: 60_000
         ) do
      {:ok, body, conn} when byte_size(body) <= @task_file_max_bytes -> {:ok, body, conn}
      {:ok, _body, _conn} -> {:error, :file_too_large}
      {:more, _partial, _conn} -> {:error, :file_too_large}
      {:error, _reason} -> {:error, :upload_incomplete}
    end
  end

  # Not a member (any more): as if there were no such attachment.
  defp member_scope(user, session, group_id, task_id) do
    case Comma.Collaborations.authorize_member(user, session, group_id, task_id) do
      {:ok, workspace} -> {:ok, workspace}
      {:error, _reason} -> {:error, :not_found}
    end
  end

  defp authorize_task_attachment_session(
         user,
         %{"session_source" => "channel_task_panel"} = session,
         group_id,
         conversation_id
       ) do
    case Comma.Conversations.preview(user, session, group_id, conversation_id) do
      {:ok, _task} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp authorize_task_attachment_session(_user, session, _group_id, _conversation_id),
    do: full_workspace_session(session)

  defp connector_token_attrs(attrs, workspace, user) do
    %{
      "name" => nonblank(attrs["name"], nil),
      "default_name" => workspace["name"] <> " Station",
      "alias" => nonblank(attrs["alias"], nil),
      "expires_in_seconds" => attrs["expires_in_seconds"],
      "registration_expires_in_seconds" => attrs["registration_expires_in_seconds"],
      "scope" => attrs["scope"],
      "stable_device_id" => attrs["stable_device_id"],
      "meta" =>
        %{
          "owner_user_id" => user["id"],
          "workspace_id" => workspace["id"],
          "surface" => "comma",
          "credential_origin" => "workspace_connector"
        }
        |> then(fn meta ->
          if workspace["kind"] == "team" and is_integer(workspace["binding_version"]),
            do: Map.put(meta, "workspace_binding_version", workspace["binding_version"]),
            else: meta
        end)
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp revoke_workspace_connector_token(conn, user, session, workspace_id, attrs) do
    token = attrs["token"]

    if is_binary(token) and byte_size(token) in 1..512 do
      with :ok <- full_workspace_session(session),
           {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
           {:ok, workspace} <- Comma.Salix.Client.impl().resolve_workspace_scope(workspace) do
        SalixEnv.ConnectorTokens.revoke_group_connector_token(
          workspace["default_group_id"],
          workspace["salix_tenant_id"],
          token
        )
      end
    else
      {:error, {:bad_request, "token is required"}}
    end
  end

  # A local file ref names a file on a member's own computer: a Team Workspace
  # takes none.
  defp register_workspace_local_file_ref(conn, user, session, workspace_id, attrs) do
    with :ok <- full_workspace_session(session),
         {:ok, registration_opts} <- local_file_registration_opts(attrs),
         {:ok, workspace} <- authorize_workspace_route(conn, user, session, workspace_id),
         {:ok, workspace} <- Comma.Salix.Client.impl().resolve_workspace_scope(workspace),
         {:ok, route} <-
           SalixEnv.LocalFileRefs.register(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             user["id"],
             attrs["stable_device_id"],
             attrs["local_file_ref"],
             registration_opts
           ) do
      {:ok,
       %{
         "local_file_ref" => route["local_file_ref"],
         "state" => "registered"
       }}
    else
      false -> {:error, :invalid_local_file_ref_request}
      {:error, _} = error -> error
    end
  end

  defp local_file_registration_opts(attrs) do
    case Map.keys(attrs) |> Enum.sort() do
      ["local_file_ref", "stable_device_id"] ->
        {:ok, []}

      [
        "connector_run_id",
        "local_file_index_version",
        "local_file_ref",
        "stable_device_id"
      ] ->
        if attrs["local_file_index_version"] == 2 do
          {:ok, connector_run_id: attrs["connector_run_id"], local_file_index_version: 2}
        else
          {:error, :invalid_local_file_ref_request}
        end

      _ ->
        {:error, :invalid_local_file_ref_request}
    end
  end

  defp local_file_ref_error(conn, :connector_owner_upgrade_required, workspace_id) do
    send_json(conn, 409, %{
      error: "connector_reconfiguration_required",
      reason: "connector_owner_missing",
      action: "reissue_connector_token",
      connector_token_endpoint: "/v1/comma/workspaces/#{workspace_id}/connector-token"
    })
  end

  defp local_file_ref_error(conn, reason, _workspace_id)
       when reason in [
              :invalid_local_file_ref,
              :invalid_local_file_device,
              :invalid_local_file_owner,
              :invalid_local_file_scope,
              :invalid_local_file_ref_request
            ],
       do: send_error(conn, 400, :invalid_local_file_ref)

  defp local_file_ref_error(conn, :local_file_ref_conflict, _workspace_id),
    do: send_error(conn, 409, :local_file_ref_conflict)

  defp local_file_ref_error(conn, reason, _workspace_id)
       when reason in [:forbidden, :not_found, :workspace_provisioning],
       do: comma_error(conn, reason)

  defp local_file_ref_error(conn, _internal_reason, _workspace_id),
    do: send_error(conn, 503, :local_file_ref_unavailable)

  defp nonblank(value, fallback) when is_binary(value) do
    case String.trim(value) do
      "" -> fallback
      trimmed -> trimmed
    end
  end

  defp nonblank(_value, fallback), do: fallback

  defp observed_checkout(workspace, user, attrs) do
    result = create_checkout(workspace, user, attrs)

    CommaWeb.CheckoutAnalytics.requested(
      user["id"],
      workspace["id"],
      attrs["plan_key"],
      attrs["client_request_id"],
      result
    )

    result
  end

  defp auto_topup_worker do
    worker = SystemsRuntime.get_env(:billing_core, :org_auto_topup_callback)

    if is_atom(worker) and Code.ensure_loaded?(worker) and
         function_exported?(worker, :personal_settings, 1) do
      {:ok, worker}
    else
      {:error, :billing_unavailable}
    end
  end

  defp create_checkout(workspace, user, attrs) do
    with {:ok, plan} <- purchase_plan(attrs, :stripe),
         {:ok, customer} <-
           BillingStripe.ensure_customer(stripe_customer_attrs(workspace, user, attrs)) do
      BillingStripe.create_checkout_session(%{
        billing_account_id: workspace["billing_account_id"],
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: workspace["id"],
        customer_id: customer.provider_customer_id,
        package_code: plan.package_code,
        package_version: plan.package_version,
        provider_price_id: plan.provider_price_id,
        mode: plan.mode,
        tax_behavior:
          Comma.Billing.PricingV1.version_for_key(plan.provider_lookup_key)[:tax_behavior],
        # DNT on the request also covers the webhook's completion event.
        analytics_opt_out: Process.get(:comma_analytics_suppressed, false),
        success_url: required_body(attrs, "success_url"),
        cancel_url: required_body(attrs, "cancel_url"),
        idempotency_key:
          "comma:checkout:#{workspace["id"]}:#{plan.provider_lookup_key}:#{required_body(attrs, "client_request_id")}"
      })
    end
  rescue
    ArgumentError -> {:error, :invalid_checkout_request}
  end

  defp create_portal(workspace, user, attrs) do
    with {:ok, customer} <-
           BillingCommerce.get_active_provider_customer(%{
             billing_account_id: workspace["billing_account_id"],
             provider: "stripe",
             provider_context: "default"
           }) do
      BillingStripe.create_customer_portal(%{
        billing_account_id: workspace["billing_account_id"],
        customer_id: customer.provider_customer_id,
        return_url: required_body(attrs, "return_url"),
        idempotency_key:
          "comma:portal:#{workspace["id"]}:#{user["id"]}:#{required_body(attrs, "client_request_id")}"
      })
    else
      {:error, :not_found} -> {:error, :stripe_customer_not_linked}
      {:error, _} = err -> err
    end
  rescue
    ArgumentError -> {:error, :invalid_portal_request}
  end

  defp create_subscription_change(workspace, user, attrs, action) do
    with {:ok, plan} <- historical_plan(attrs),
         :ok <- subscription_plan(plan),
         :ok <- synced_price(plan),
         {:ok, command} <- subscription_provider_attrs(workspace, user, attrs) do
      command =
        Map.merge(command, %{
          provider_price_id: plan.provider_price_id,
          purchasable_keys: current_billing_keys(),
          changeable_keys: Comma.Billing.PricingV1.changeable_keys(),
          success_url: attrs["success_url"],
          current_price_id: attrs["current_price_id"],
          period_end: attrs["period_end"],
          proration_date: attrs["proration_date"]
        })

      case action do
        :preview -> BillingStripe.preview_subscription_change(command)
        :change -> BillingStripe.change_subscription(command)
      end
    end
  rescue
    ArgumentError -> {:error, :invalid_subscription_change_request}
  end

  defp subscription_provider_attrs(workspace, user, attrs) do
    account_id = workspace["billing_account_id"]

    with {:ok, subscription} <- Comma.Billing.active_subscription(account_id),
         :ok <- stripe_managed(subscription),
         {:ok, customer} <-
           BillingCommerce.get_active_provider_customer(%{
             billing_account_id: account_id,
             provider: "stripe",
             provider_context: "default"
           }) do
      {:ok,
       %{
         billing_account_id: account_id,
         customer_id: customer.provider_customer_id,
         subscription_id: subscription.source_id,
         idempotency_key:
           "comma:subscription-change:#{workspace["id"]}:#{user["id"]}:#{required_body(attrs, "client_request_id")}"
       }}
    else
      {:error, :not_found} -> {:error, :active_subscription_not_found}
      {:error, _} = error -> error
    end
  rescue
    ArgumentError -> {:error, :invalid_subscription_change_request}
  end

  # The App Store and Google Play own changes and cancellation of their subscriptions.
  defp stripe_managed(%{provider: "stripe"}), do: :ok

  defp stripe_managed(%{provider: provider}) when provider in ["apple", "google"],
    do: {:error, :subscription_managed_by_store}

  defp stripe_managed(_subscription), do: {:error, :active_subscription_not_found}

  defp subscription_plan(%{mode: "subscription"}), do: :ok
  defp subscription_plan(_plan), do: {:error, :subscription_plan_required}

  defp subscription_change_error(conn, :team_workspace_billing_managed_by_org),
    do: send_error(conn, 403, :team_workspace_billing_managed_by_org)

  defp subscription_change_error(conn, reason)
       when reason in [
              :active_subscription_not_found,
              :subscription_managed_by_store,
              :stripe_customer_not_linked,
              :subscription_plan_already_active,
              :subscription_payment_pending,
              :subscription_quote_changed,
              :subscription_renewal_cancelled,
              :plan_not_purchasable,
              :subscription_billing_period_change_unavailable
            ],
       do: send_error(conn, 409, reason)

  defp subscription_change_error(conn, reason)
       when reason in [
              :stripe_not_configured,
              :stripe_subscription_item_missing,
              :stripe_subscription_item_unsupported
            ],
       do: send_error(conn, 503, :subscription_change_unavailable)

  defp subscription_change_error(conn, reason)
       when reason in [
              :invalid_subscription_change_request,
              :subscription_plan_required
            ],
       do: send_error(conn, 400, reason)

  defp subscription_change_error(conn, %Stripe.Error{}),
    do: send_error(conn, 502, :subscription_change_unavailable)

  defp subscription_change_error(conn, reason), do: comma_error(conn, reason)

  defp stripe_customer_attrs(workspace, user, attrs) do
    %{
      billing_account_id: workspace["billing_account_id"],
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: workspace["id"],
      billing_email: user["email"],
      display_name: workspace["name"],
      created_by_actor_type: "comma_user",
      created_by_actor_id: user["id"],
      idempotency_key: "comma:customer:#{workspace["id"]}",
      metadata: %{
        "workspace_id" => workspace["id"],
        "checkout_request_id" => attrs["client_request_id"] || attrs[:client_request_id]
      }
    }
  end

  defp public_billing_session(session), do: Map.take(session, ["id", "url", "provider"])

  defp apple_provider(%{"provider" => "apple"}), do: :ok
  defp apple_provider(_attrs), do: {:error, :invalid_store_provider}

  defp billing_owner(workspace) do
    %{
      billing_account_id: workspace["billing_account_id"],
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: workspace["id"]
    }
  end

  # The email of a Billing Account's workspace owner. BillingApple records a
  # sandbox transaction only for an owner at a sandbox email domain.
  defp billing_owner_email(%{product_owner_type: "workspace", product_owner_id: id}) do
    with {:ok, workspace} <- Comma.Workspaces.get(id),
         {:ok, %{"status" => "active", "email" => email}} <-
           Comma.Accounts.get_user(workspace["owner_user_id"]) do
      email
    else
      _ -> nil
    end
  end

  defp billing_owner_email(_owner), do: nil

  # An App Store subscription changes through StoreKit. Another channel's
  # running subscription blocks it.
  defp store_subscription_allowed(workspace, %{mode: "subscription"}) do
    case Comma.Billing.active_subscription(workspace["billing_account_id"]) do
      {:ok, %{provider: provider}} when provider in ["stripe", "google"] ->
        {:error, :subscription_active_elsewhere}

      _ ->
        :ok
    end
  end

  defp store_subscription_allowed(_workspace, _plan), do: :ok

  defp store_error(conn, :team_workspace_billing_managed_by_org),
    do: send_error(conn, 403, :team_workspace_billing_managed_by_org)

  defp store_error(conn, reason)
       when reason in [:invalid_store_provider, :invalid_plan_selector, :invalid_transaction_id],
       do: send_error(conn, 400, reason)

  defp store_error(conn, :apple_transaction_not_found),
    do: send_error(conn, 404, :apple_transaction_not_found)

  defp store_error(conn, reason)
       when reason in [
              :subscription_active_elsewhere,
              :plan_not_purchasable,
              :stripe_price_not_synced
            ],
       do: send_error(conn, 409, reason)

  # Reporting these again cannot change the result: the client finishes the
  # transaction. The same reasons answer an App Store notification with 200.
  defp store_error(conn, reason)
       when reason in [
              :apple_account_unknown,
              :apple_bundle_mismatch,
              :apple_unpaid_transaction,
              :apple_product_type_mismatch,
              :apple_sandbox_not_allowed,
              :apple_family_shared_not_allowed
            ] do
    Logger.warning("store transaction not recordable: #{inspect(reason)}")
    send_error(conn, 422, :store_transaction_not_recordable)
  end

  defp store_error(conn, :apple_not_configured), do: send_error(conn, 503, :store_unavailable)

  # A failed store API read is the store's failure, not the request's: the client reports again.
  defp store_error(conn, {kind, _detail} = reason)
       when kind in [:apple_http_status, :apple_unavailable],
       do: store_unavailable(conn, reason)

  defp store_error(conn, reason)
       when reason in [:not_found, :forbidden, :workspace_provisioning, :expired] or
              is_tuple(reason),
       do: comma_error(conn, reason)

  defp store_error(conn, reason), do: store_unavailable(conn, reason)

  defp store_unavailable(conn, reason) do
    Logger.error("store transaction not recorded: #{inspect(reason)}")
    send_error(conn, 502, :store_unavailable)
  end

  defp public_sale_billing_plan(plan) do
    policy = BillingCommerce.PackageCatalog.effective_usage_policy(plan)

    Map.put(
      public_billing_plan(plan),
      "credit_multipliers",
      CommaWeb.AdminPackageMultipliers.multipliers(policy)
    )
  end

  defp public_billing_plan(plan) do
    %{
      "plan_key" => plan.provider_lookup_key,
      "provider_lookup_key" => plan.provider_lookup_key,
      "package_code" => plan.package_code,
      "package_version" => plan.package_version,
      "mode" => plan.mode,
      "name" => plan.name,
      "currency" => plan.currency,
      "amount_minor" => plan.amount_minor,
      "grant_credits" => plan.grant_credits,
      "grant_period" => plan.grant_period,
      "billing_period" => plan.billing_period,
      # The App Store product id equals the plan key.
      "apple_product_id" =>
        if(
          BillingApple.configured?() and
            Comma.Billing.PricingV1.supports_channel?(plan, :apple),
          do: plan.provider_lookup_key
        )
    }
  end

  defp public_package_version(version) do
    version
    |> Map.take([
      :id,
      :package_code,
      :package_name,
      :version,
      :surface,
      :kind,
      :billing_period,
      :grant_credits,
      :grant_period,
      :currency,
      :amount_minor,
      :effective_at,
      :expires_at,
      :status
    ])
    |> stringify_datetime(:effective_at)
    |> stringify_datetime(:expires_at)
  end

  defp public_redeem_code(code, opts \\ []) do
    base =
      code
      |> Map.take([
        :id,
        :display_prefix,
        :package_code,
        :package_version,
        :code_type,
        :surface,
        :scope_product_owner_type,
        :scope_product_owner_id,
        :status,
        :max_redemptions,
        :per_account_limit,
        :valid_from,
        :expires_at,
        :metadata
      ])
      |> stringify_datetime(:valid_from)
      |> stringify_datetime(:expires_at)

    if Keyword.get(opts, :include_plaintext?, false) and is_binary(code[:code]) do
      Map.put(base, :code, code[:code])
    else
      base
    end
  end

  defp public_redemption(redemption) do
    Map.take(redemption, [
      :id,
      :redeem_code_id,
      :billing_account_id,
      :surface,
      :product_owner_type,
      :product_owner_id,
      :source_type,
      :source_id,
      :source_event_id,
      :idempotency_key,
      :operator_snapshot,
      :status,
      :metadata
    ])
  end

  defp public_redemption_result(result) do
    result
    |> Map.take([:redemption, :grant, :subscription, :cycles, :idempotent])
    |> Map.update(:redemption, nil, &public_redemption/1)
    |> Map.update(:grant, nil, &public_grant/1)
    |> Map.update(:cycles, [], fn cycles ->
      Enum.map(cycles || [], fn
        %{grant: grant} = cycle -> Map.put(cycle, :grant, public_grant(grant))
        cycle -> cycle
      end)
    end)
  end

  defp public_manual_grant_result(result) do
    result
    |> Map.take([:manual_grant, :grant, :idempotent])
    |> Map.update(:manual_grant, nil, &public_manual_grant/1)
    |> Map.update(:grant, nil, &public_grant/1)
  end

  defp public_manual_grant(nil), do: nil

  defp public_manual_grant(manual_grant) do
    manual_grant
    |> Map.take([
      :id,
      :billing_account_id,
      :package_code,
      :package_version,
      :source_type,
      :source_id,
      :source_event_id,
      :operator_snapshot,
      :valid_from,
      :expires_at,
      :credit_grant_id,
      :status
    ])
    |> stringify_datetime(:valid_from)
    |> stringify_datetime(:expires_at)
  end

  defp public_grant(nil), do: nil

  defp public_grant(grant) do
    grant
    |> Map.take([
      :id,
      :billing_account_id,
      :package_code,
      :package_version,
      :initial_credits,
      :remaining_credits,
      :valid_from,
      :expires_at,
      :source_type,
      :source_id,
      :source_event_id,
      :status
    ])
    |> stringify_datetime(:valid_from)
    |> stringify_datetime(:expires_at)
  end

  # A key the source map does not carry stays absent: writing `null` would
  # claim the value is unset when the issuing path only did not return it.
  defp stringify_datetime(map, key) do
    case map do
      %{^key => %DateTime{} = value} -> Map.put(map, key, DateTime.to_iso8601(value))
      _ -> map
    end
  end

  defp redeem_apply_status(:redeem_code_not_found), do: 404
  defp redeem_apply_status(:redeem_code_expired), do: 409
  defp redeem_apply_status(:redeem_code_disabled), do: 409
  defp redeem_apply_status(:redeem_scope_mismatch), do: 409
  defp redeem_apply_status(:redeem_code_max_redemptions_reached), do: 409
  defp redeem_apply_status(:redeem_code_account_limit_reached), do: 409
  defp redeem_apply_status(:redeem_idempotency_key_conflict), do: 409
  defp redeem_apply_status(:subscription_already_exists), do: 409
  defp redeem_apply_status(:subscription_checkout_pending), do: 409
  defp redeem_apply_status(_reason), do: 400

  defp comma_billing_plans do
    with {:ok, plans} <-
           BillingCommerce.list_provider_plans(%{
             surface: "comma",
             provider: "stripe",
             synced_only: true
           }) do
      keys = current_billing_keys()
      {:ok, Enum.filter(plans, &(&1.provider_lookup_key in keys and purchasable?(&1)))}
    end
  end

  defp current_billing_keys, do: Comma.Billing.PricingV1.purchasable_keys()

  defp purchase_plan(attrs, channel) do
    lookup_key = plan_key(attrs)
    keys = current_billing_keys()

    cond do
      lookup_key not in keys and is_nil(Comma.Billing.PricingV1.version_for_key(lookup_key)) ->
        {:error, :invalid_plan_selector}

      lookup_key not in keys ->
        {:error, :plan_not_purchasable}

      true ->
        with {:ok, plan} <- historical_plan(attrs),
             :ok <- synced_price(plan) do
          if purchasable?(plan) and Comma.Billing.PricingV1.supports_channel?(plan, channel),
            do: {:ok, plan},
            else: {:error, :plan_not_purchasable}
        end
    end
  end

  defp historical_plan(attrs) do
    BillingCommerce.get_provider_plan(%{
      surface: "comma",
      provider: "stripe",
      provider_lookup_key: plan_key(attrs)
    })
  end

  defp plan_key(attrs) do
    attrs["plan_key"] || attrs[:plan_key] ||
      attrs["provider_lookup_key"] || attrs[:provider_lookup_key]
  end

  defp purchasable?(plan), do: plan.provider_metadata["comma_purchasable"] == true

  defp redeem_package_versions(true, versions) do
    with {:ok, plans} <- comma_billing_plans() do
      ids = MapSet.new(plans, & &1.id)
      {:ok, Enum.filter(versions, &MapSet.member?(ids, &1.id))}
    end
  end

  defp redeem_package_versions(false, versions), do: {:ok, versions}

  defp authorize_redeem_package(%{surface: "comma"} = version) do
    with {:ok, plans} <- comma_billing_plans() do
      if Enum.any?(plans, &(&1.id == version.id)), do: :ok, else: {:error, :plan_not_purchasable}
    end
  end

  defp authorize_redeem_package(_version), do: :ok

  defp synced_price(%{provider_price_id: price_id}) when is_binary(price_id) and price_id != "",
    do: :ok

  defp synced_price(_plan), do: {:error, :stripe_price_not_synced}

  defp required_body(attrs, key) do
    value = attrs[key]

    if is_binary(value) and String.trim(value) != "" do
      value
    else
      raise ArgumentError, "missing #{key}"
    end
  end

  defp billing_summary(workspace) do
    if Capabilities.allowed?(workspace["kind"], :org_billing),
      do: org_billing_summary(workspace),
      else: personal_billing_summary(workspace)
  end

  defp org_billing_summary(workspace) do
    account_id = workspace["billing_account_id"]
    org_id = workspace["org_id"]
    now = SystemsClock.utc_now()

    {purchased_seats, seats_unavailable} =
      if is_binary(org_id) and org_id != "",
        do: org_purchased_seats(org_id),
        else: {0, false}

    team_pool =
      case BillingCore.TeamWorkspacePools.get_member_summary(account_id, now) do
        {:ok, summary} ->
          # The pool's use in the current service window, as the org's
          # admin console counts it. Grants carried over from earlier windows
          # and prepaid packs add only what is left of them.
          {:ok, %{pool: pool}} =
            BillingCore.TeamWorkspacePools.get_org_usage_snapshot(summary.org_id, now,
              bft_user_ids: []
            )

          pool_remaining = pool.remaining_credits
          pool_used = pool.used_credits
          pool_total = pool_used + pool_remaining

          %{
            "org_id" => summary.org_id,
            "org_name" => workspace["org_name"],
            "pool_billing_account_id" => summary.pool_billing_account_id,
            "pool_total_credits" => pool_total,
            "pool_used_credits" => pool_used,
            "pool_remaining_credits" => pool_remaining,
            "pool_prepaid_credits" => pool.prepaid_credits,
            "cft_billed_separately" => not Map.get(summary, :cft_shares_pool, false),
            "purchased_seats" => purchased_seats,
            "seats_unavailable" => seats_unavailable,
            "member_cap_credits" => summary.cap_credits,
            "cap_is_custom" => summary.cap_is_custom,
            "member_used_credits" => summary.used_credits,
            "member_remaining_credits" => summary.member_remaining_credits,
            "effective_remaining_credits" => summary.effective_remaining_credits,
            "status" => summary.status,
            "period_start" =>
              if(summary.period_start, do: DateTime.to_iso8601(summary.period_start)),
            "period_end" => if(summary.period_end, do: DateTime.to_iso8601(summary.period_end))
          }

        :not_team_member ->
          %{
            "org_id" => org_id,
            "org_name" => workspace["org_name"],
            "pool_billing_account_id" =>
              if(is_binary(org_id),
                do: BillingCore.TeamWorkspacePools.pool_billing_account_id(org_id)
              ),
            "pool_total_credits" => 0,
            "pool_used_credits" => 0,
            "pool_remaining_credits" => 0,
            "purchased_seats" => purchased_seats,
            "seats_unavailable" => seats_unavailable,
            "member_cap_credits" => 0,
            "cap_is_custom" => false,
            "member_used_credits" => 0,
            "member_remaining_credits" => 0,
            "effective_remaining_credits" => 0,
            "status" => "suspended",
            "period_start" => nil,
            "period_end" => nil
          }
      end

    %{
      "billing_account_id" => account_id,
      "workspace_kind" => "team",
      "org_id" => org_id,
      "org_name" => workspace["org_name"],
      "managed_by_org" => true,
      "current_credits" => team_pool["effective_remaining_credits"],
      "non_llm_credits" => 0,
      "non_llm_credits_expires_at" => nil,
      "active_subscription" => nil,
      "active_grants" => [],
      "team_pool" => team_pool
    }
  end

  # `{purchased_seats, seats_unavailable}` of the org's own billing account
  # (legacy orgs own `bridge-ba-*`). Unmanaged orgs have no seat licensing.
  defp org_purchased_seats(org_id) do
    case BillingCore.TeamWorkspacePools.resolve_org_billing_account_id(org_id, timeout: 1_000) do
      {:ok, account_id} ->
        case BillingCore.TeamsAccess.check(account_id) do
          {:ok, seats} when is_integer(seats) and seats >= 0 ->
            {seats, false}

          {:ok, :self_serve} ->
            case BillingCore.TeamsAccess.self_serve_seat_state(account_id) do
              {:ok, %{purchased: seats}} -> {seats, false}
              {:error, _} -> {nil, true}
            end

          {:ok, :unmanaged} ->
            {nil, false}

          {:error, :billing_account_not_found} ->
            {0, false}

          {:error, :teams_subscription_required} ->
            {0, false}

          _ ->
            {nil, true}
        end

      {:error, _} ->
        {nil, true}
    end
  rescue
    _ -> {nil, true}
  catch
    :exit, _ -> {nil, true}
  end

  defp personal_billing_summary(workspace) do
    account_id = workspace["billing_account_id"]
    summary = Comma.Billing.personal_summary(account_id, &BillingCommerce.get_provider_plan/1)

    %{
      billing_account_id: account_id,
      workspace_kind: workspace["kind"] || "standard",
      org_id: nil,
      org_name: nil,
      managed_by_org: false,
      team_pool: nil,
      current_credits: summary.current_credits,
      held_credits: summary.held_credits,
      available_credits: summary.available_credits,
      non_llm_credits: summary.non_llm_credits,
      non_llm_credits_expires_at: summary.non_llm_credits_expires_at,
      active_subscription: public_active_subscription(summary.active_subscription),
      active_grants:
        Enum.map(summary.active_grants, fn grant ->
          grant
          |> stringify_datetime(:valid_from)
          |> stringify_datetime(:expires_at)
        end)
    }
    |> stringify_datetime(:non_llm_credits_expires_at)
  end

  defp public_active_subscription(nil), do: nil

  defp public_active_subscription(%{plan: plan} = subscription) do
    %{subscription | plan: if(plan, do: public_billing_plan(plan))}
  end

  defp send_comma_sse(
         conn,
         _conversation_id,
         snapshot,
         events,
         stream_context,
         wait_ms,
         stream_window_ms
       ) do
    started = SystemsClock.monotonic_time()
    stream_context = monitor_stream_owners(stream_context)

    if is_binary(stream_context[:participant_id]) do
      SalixStore.Stations.Events.subscribe_profiles(
        get_in(stream_context, [:workspace, "salix_tenant_id"])
      )
    end

    participant_status = stream_context[:participant_status] || %{}

    initial_draft =
      case participant_status["draft"] do
        draft when is_map(draft) -> participant_draft_state(draft, stream_context)
        _ -> nil
      end

    snapshot = Map.put(snapshot, "stream", %{"drafts" => true, "window_ms" => stream_window_ms})

    # One presentation frame, not a cross-owner storage transaction. The same
    # reliable Participant read supplies status and the draft or explicit absence.
    # An unavailable read omits the field without disabling canonical Messages
    # or claiming that the current response has ended.
    snapshot =
      if is_map(stream_context[:participant_status]) do
        Map.put(
          snapshot,
          "participant_draft",
          snapshot_participant_draft(initial_draft, stream_context)
        )
      else
        snapshot
      end

    initial_public_status =
      Comma.Conversations.public_participant_status(
        participant_status["activity"],
        stream_context
      )

    snapshot =
      case initial_public_status do
        %{} = status -> Map.put(snapshot, "participant_status", status)
        nil -> snapshot
      end

    stream_context =
      stream_context
      |> Map.put(:participant_activity, participant_status["activity"])
      |> Map.put(:participant_public_status, initial_public_status)

    conn =
      conn
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_header("connection", "keep-alive")

    SalixWeb.EventStream.open(conn, CommaWeb.EventStreams, fn conn ->
      CommaProduct.Telemetry.emit_operation(
        :sse_connect,
        :ok,
        SystemsClock.monotonic_time() - started
      )

      conn =
        case chunk_event(conn, "snapshot", snapshot) do
          {:ok, conn} ->
            CommaProduct.Telemetry.emit_operation(
              :sse_first_event,
              :ok,
              SystemsClock.monotonic_time() - started
            )

            with {:ok, conn} <- chunk_events(conn, events),
                 {:ok, conn, nil, initial_display_status} <-
                   chunk_participant_status(
                     conn,
                     Map.delete(participant_status, "draft"),
                     stream_context,
                     nil
                   ),
                 {:ok, conn, draft_state} <-
                   chunk_started_participant_draft(conn, initial_draft, stream_context) do
              now_ms = SystemsClock.monotonic_time(:millisecond)

              stream_context =
                Map.put(stream_context, :participant_public_status, initial_display_status)

              comma_sse_loop(
                conn,
                now_ms + wait_ms,
                stream_context,
                draft_state,
                now_ms + comma_sse_heartbeat_ms()
              )
            else
              _ -> conn
            end

          _ ->
            CommaProduct.Telemetry.emit_operation(
              :sse_first_event,
              :error,
              SystemsClock.monotonic_time() - started
            )

            conn
        end

      conn
    end)
  end

  defp send_task_list_sse(conn, stream_context, wait_ms) do
    participants =
      Map.new(stream_context.task_participants, fn {id, participant} ->
        {id, Map.put(participant, :owner_ref, SystemsRuntime.Proc.monitor(participant.owner_pid))}
      end)

    worker_sessions =
      stream_context
      |> Map.get(:worker_sessions, [])
      |> Enum.map(fn session ->
        cond do
          tp = participants[session.participant_id] ->
            %{session | owner_ref: tp.owner_ref}

          SystemsRuntime.Proc.is_process(session.owner_pid) ->
            %{session | owner_ref: SystemsRuntime.Proc.monitor(session.owner_pid)}

          true ->
            session
        end
      end)

    participants = reconcile_primary_task_participant(participants, worker_sessions)

    now_ms = SystemsClock.monotonic_time(:millisecond)

    if is_binary(stream_context[:conversation_id]) do
      SalixStore.Stations.Events.subscribe_profiles(
        get_in(stream_context, [:workspace, "salix_tenant_id"])
      )
    end

    stream_context =
      stream_context
      |> Map.put(:task_participants, participants)
      |> Map.put(:worker_sessions, worker_sessions)
      |> schedule_worker_session_retry(now_ms)

    owner_ref =
      case stream_context[:owner_pid] do
        owner_pid when SystemsRuntime.Proc.is_process(owner_pid) ->
          SystemsRuntime.Proc.monitor(owner_pid)

        _other ->
          nil
      end

    conn =
      conn
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_header("connection", "keep-alive")

    SalixWeb.EventStream.open(conn, CommaWeb.EventStreams, fn conn ->
      with {:ok, conn} <- chunk_task_list_resync(conn, stream_context),
           {:ok, conn, stream_context} <- chunk_task_participant_statuses(conn, stream_context) do
        deadline_ms = if wait_ms == :infinity, do: nil, else: now_ms + wait_ms

        task_list_sse_loop(
          conn,
          deadline_ms,
          stream_context,
          owner_ref,
          now_ms + comma_sse_heartbeat_ms()
        )
      else
        _error -> conn
      end
    end)
  end

  # The Group change feed (`?changes=1`): a resync barrier, then one frame per
  # mutation the session may see. Owner loss closes the stream; the client
  # reconnects and resyncs, which is the only recovery for lost wakeups.
  defp send_group_change_sse(conn, context, wait_ms) do
    owner_ref =
      if SystemsRuntime.Proc.is_process(context.owner_pid),
        do: SystemsRuntime.Proc.monitor(context.owner_pid)

    conn =
      conn
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_header("connection", "keep-alive")

    SalixWeb.EventStream.open(conn, CommaWeb.EventStreams, fn conn ->
      resync = %{
        "type" => "conversation_changes_resync_required",
        "group_id" => context.group_id,
        "version" => context.version
      }

      case chunk_event(conn, resync["type"], resync) do
        {:ok, conn} ->
          now_ms = SystemsClock.monotonic_time(:millisecond)
          deadline_ms = if wait_ms == :infinity, do: nil, else: now_ms + wait_ms

          group_change_loop(
            conn,
            deadline_ms,
            context,
            owner_ref,
            now_ms + comma_sse_heartbeat_ms()
          )

        _error ->
          conn
      end
    end)
  end

  defp group_change_loop(conn, deadline_ms, context, owner_ref, heartbeat_at_ms) do
    now_ms = SystemsClock.monotonic_time(:millisecond)

    cond do
      is_integer(deadline_ms) and now_ms >= deadline_ms ->
        conn

      heartbeat_at_ms <= now_ms ->
        case chunk_heartbeat(conn) do
          {:ok, conn} ->
            next_heartbeat = now_ms + comma_sse_heartbeat_ms()
            group_change_loop(conn, deadline_ms, context, owner_ref, next_heartbeat)

          _error ->
            conn
        end

      true ->
        timeout =
          if is_integer(deadline_ms),
            do: min(deadline_ms - now_ms, heartbeat_at_ms - now_ms),
            else: heartbeat_at_ms - now_ms

        SystemsClock.vreceive do
          {SalixWeb.EventStream, :draining} ->
            conn

          {:EXIT, _parent, :shutdown} = exit_message ->
            SalixWeb.EventStream.forward_shutdown(conn, exit_message)

          {:group_conversation_mutated, group_id, mutation, version}
          when group_id == context.group_id ->
            case Comma.Conversations.change_frame(context, mutation, version) do
              nil ->
                group_change_loop(conn, deadline_ms, context, owner_ref, heartbeat_at_ms)

              frame ->
                case chunk_event(conn, frame["type"], frame) do
                  {:ok, conn} ->
                    group_change_loop(conn, deadline_ms, context, owner_ref, heartbeat_at_ms)

                  _error ->
                    conn
                end
            end

          {:DOWN, ^owner_ref, :process, _owner_pid, _reason} when is_reference(owner_ref) ->
            conn

          _unrelated ->
            group_change_loop(conn, deadline_ms, context, owner_ref, heartbeat_at_ms)
        after
          timeout ->
            group_change_loop(conn, deadline_ms, context, owner_ref, heartbeat_at_ms)
        end
    end
  end

  defp chunk_task_participant_statuses(conn, %{conversation_id: nil} = context),
    do: {:ok, conn, context}

  defp chunk_task_participant_statuses(conn, context) do
    {payload, next_context} = Comma.Conversations.task_participant_statuses_with_state(context)

    case chunk_event(conn, "task_participant_statuses", payload) do
      {:ok, conn} -> {:ok, conn, next_context}
      error -> error
    end
  end

  # Exact invalidations re-read only the named Participant; owner loss clears
  # only that participant. See tla/salix/TaskParticipantStatus.tla.
  defp update_task_participant(context, group_id, conversation_id, participant_id) do
    with true <- group_id == context.workspace["default_group_id"],
         true <- conversation_id == context.conversation_id do
      context =
        if known_task_participant?(context, participant_id) do
          context
        else
          {synced, _changed?} = sync_task_worker_sessions_and_monitor(context)
          synced
        end

      participant =
        context.task_participants[participant_id] ||
          Enum.find(
            Map.get(context, :worker_sessions, []),
            &(&1.participant_id == participant_id)
          )

      case participant do
        %{owner_ref: ref} when is_reference(ref) ->
          case Comma.Conversations.participant_status(participant) do
            {:ok, status} ->
              context =
                if Map.has_key?(context.task_participants, participant_id),
                  do: put_in(context, [:task_participants, participant_id, :status], status),
                  else: context

              worker_sessions =
                context
                |> Map.get(:worker_sessions, [])
                |> Enum.map(fn session ->
                  if session.participant_id == participant_id,
                    do: %{session | status: status},
                    else: session
                end)

              Map.put(context, :worker_sessions, worker_sessions)

            _ ->
              context
          end

        _ ->
          context
      end
    else
      _ -> context
    end
  end

  defp known_task_participant?(context, participant_id) do
    Map.has_key?(context.task_participants, participant_id) or
      Enum.any?(Map.get(context, :worker_sessions, []), &(&1.participant_id == participant_id))
  end

  defp sync_task_worker_sessions_and_monitor(context) do
    {next, changed?, new_entries, removed_refs} =
      Comma.Conversations.sync_task_worker_sessions(context)

    Enum.each(removed_refs, fn ref ->
      SystemsRuntime.Proc.demonitor(ref, [:flush])
    end)

    new_refs =
      Map.new(new_entries, fn entry ->
        {entry.participant_id, SystemsRuntime.Proc.monitor(entry.owner_pid)}
      end)

    worker_sessions =
      next
      |> Map.get(:worker_sessions, [])
      |> Enum.map(fn session ->
        case new_refs[session.participant_id] do
          ref when is_reference(ref) -> %{session | owner_ref: ref}
          _ -> session
        end
      end)

    task_participants =
      Enum.reduce(new_entries, Map.get(next, :task_participants, %{}), fn entry, acc ->
        ref = new_refs[entry.participant_id]

        cond do
          Map.has_key?(acc, entry.participant_id) ->
            Map.update!(acc, entry.participant_id, fn tp ->
              %{tp | owner_pid: entry.owner_pid, owner_ref: ref, status: entry.status}
            end)

          entry.is_primary ->
            Map.put(acc, entry.participant_id, %{entry | owner_ref: ref})

          true ->
            acc
        end
      end)

    task_participants =
      task_participants
      |> reconcile_primary_task_participant(worker_sessions)

    {next
     |> Map.put(:task_participants, task_participants)
     |> Map.put(:worker_sessions, worker_sessions), changed?}
  end

  # Ensures legacy `participants` (capped at <= 2) always reflects a live primary
  # worker even when initial primary subscription failed and `worker_sessions`
  # recovered it, sharing the exact same monitor ref without double-monitoring.
  defp reconcile_primary_task_participant(participants, worker_sessions) do
    case Enum.find(worker_sessions, fn s ->
           s.is_primary and SystemsRuntime.Proc.is_process(s.owner_pid) and
             is_reference(s.owner_ref)
         end) do
      nil ->
        participants

      primary ->
        case participants[primary.participant_id] do
          %{owner_pid: pid} when pid != nil ->
            participants

          %{} = existing ->
            Map.put(participants, primary.participant_id, %{
              existing
              | owner_pid: primary.owner_pid,
                owner_ref: primary.owner_ref,
                status: primary.status
            })

          nil ->
            Map.put(participants, primary.participant_id, primary)
        end
    end
  end

  # Bounded retry cadence per SSE connection: at most 5 short retries (<= 1.9s total) for
  # unsubscribed worker sessions or transient roster read failures (max 6 sessions/Task),
  # falling back to the SSE heartbeat interval thereafter.
  @worker_retry_backoffs_ms [50, 100, 250, 500, 1_000]

  defp has_unsubscribed_worker_session?(context) do
    context
    |> Map.get(:worker_sessions, [])
    |> Enum.any?(fn s -> is_nil(s.owner_pid) end)
  end

  defp needs_worker_session_retry?(context) do
    context[:worker_roster_sync_halted] != true and
      (has_unsubscribed_worker_session?(context) or context[:worker_roster_sync_pending] == true)
  end

  defp schedule_worker_session_retry(context, now_ms) do
    if needs_worker_session_retry?(context) do
      attempt = Map.get(context, :worker_retry_attempt, 0)

      case Enum.at(@worker_retry_backoffs_ms, attempt) do
        delay when is_integer(delay) ->
          context
          |> Map.put(:worker_retry_at_ms, now_ms + delay)
          |> Map.put(:worker_retry_attempt, attempt + 1)

        nil ->
          Map.put(context, :worker_retry_at_ms, nil)
      end
    else
      context
      |> Map.put(:worker_retry_at_ms, nil)
      |> Map.put(:worker_retry_attempt, 0)
    end
  end

  # The person's requests changed, sent or received: their client reads them again.
  defp task_requests_invalidated(conn, deadline_ms, stream_context, owner_ref, heartbeat_at_ms) do
    case chunk_event(conn, "task_requests_invalidated", %{
           "type" => "task_requests_invalidated",
           "group_id" => stream_context.group_id
         }) do
      {:ok, conn} ->
        task_list_sse_loop(conn, deadline_ms, stream_context, owner_ref, heartbeat_at_ms)

      _error ->
        conn
    end
  end

  defp task_list_sse_loop(conn, deadline_ms, stream_context, owner_ref, heartbeat_at_ms) do
    now_ms = SystemsClock.monotonic_time(:millisecond)
    retry_at_ms = stream_context[:worker_retry_at_ms]

    cond do
      is_integer(deadline_ms) and now_ms >= deadline_ms ->
        conn

      is_integer(retry_at_ms) and retry_at_ms <= now_ms ->
        {next_context, roster_changed?} = sync_task_worker_sessions_and_monitor(stream_context)
        next_context = schedule_worker_session_retry(next_context, now_ms)

        if roster_changed? do
          continue_task_participant_stream(
            conn,
            deadline_ms,
            next_context,
            owner_ref,
            heartbeat_at_ms
          )
        else
          task_list_sse_loop(conn, deadline_ms, next_context, owner_ref, heartbeat_at_ms)
        end

      heartbeat_at_ms <= now_ms ->
        case chunk_heartbeat(conn) do
          {:ok, conn} ->
            next_heartbeat = now_ms + comma_sse_heartbeat_ms()

            if needs_worker_session_retry?(stream_context) do
              {next_context, roster_changed?} =
                sync_task_worker_sessions_and_monitor(stream_context)

              next_context = schedule_worker_session_retry(next_context, now_ms)

              if roster_changed? do
                continue_task_participant_stream(
                  conn,
                  deadline_ms,
                  next_context,
                  owner_ref,
                  next_heartbeat
                )
              else
                task_list_sse_loop(conn, deadline_ms, next_context, owner_ref, next_heartbeat)
              end
            else
              task_list_sse_loop(conn, deadline_ms, stream_context, owner_ref, next_heartbeat)
            end

          _error ->
            conn
        end

      true ->
        timeout =
          [deadline_ms, heartbeat_at_ms, retry_at_ms]
          |> Enum.filter(&is_integer/1)
          |> Enum.map(&max(&1 - now_ms, 0))
          |> Enum.min()

        SystemsClock.vreceive do
          {SalixWeb.EventStream, :draining} ->
            conn

          {:EXIT, _parent, :shutdown} = exit_message ->
            SalixWeb.EventStream.forward_shutdown(conn, exit_message)

          {:group_conversation_list_invalidated, group_id, kind, conversation_id, version} ->
            # A member's stream says nothing of the host's other Tasks.
            if group_id == stream_context[:group_id] and kind == stream_context[:kind] and
                 (is_nil(stream_context[:member]) or
                    conversation_id == stream_context[:conversation_id]) do
              case chunk_task_list_invalidation(conn, stream_context, version) do
                {:ok, conn} ->
                  {next_context, roster_changed?} =
                    if conversation_id == stream_context[:conversation_id] do
                      {synced, changed?} = sync_task_worker_sessions_and_monitor(stream_context)

                      next =
                        if synced[:worker_roster_sync_pending] == true do
                          synced
                          |> Map.put(:worker_retry_attempt, 0)
                          |> schedule_worker_session_retry(now_ms)
                        else
                          schedule_worker_session_retry(synced, now_ms)
                        end

                      {next, changed?}
                    else
                      {stream_context, false}
                    end

                  if roster_changed? do
                    continue_task_participant_stream(
                      conn,
                      deadline_ms,
                      next_context,
                      owner_ref,
                      heartbeat_at_ms
                    )
                  else
                    task_list_sse_loop(
                      conn,
                      deadline_ms,
                      next_context,
                      owner_ref,
                      heartbeat_at_ms
                    )
                  end

                _error ->
                  conn
              end
            else
              task_list_sse_loop(
                conn,
                deadline_ms,
                stream_context,
                owner_ref,
                heartbeat_at_ms
              )
            end

          :collaborations_changed ->
            # A member removed, or who left, is told nothing more.
            if stream_context[:member] && not Comma.Conversations.member?(stream_context.member) do
              conn
            else
              task_list_sse_loop(conn, deadline_ms, stream_context, owner_ref, heartbeat_at_ms)
            end

          {:station_tasks_invalidated, group_id} ->
            if stream_context[:station_tasks] == true and group_id == stream_context[:group_id] do
              case chunk_event(conn, "station_tasks_invalidated", %{
                     "type" => "station_tasks_invalidated",
                     "group_id" => group_id
                   }) do
                {:ok, conn} ->
                  task_list_sse_loop(
                    conn,
                    deadline_ms,
                    stream_context,
                    owner_ref,
                    heartbeat_at_ms
                  )

                _error ->
                  conn
              end
            else
              task_list_sse_loop(conn, deadline_ms, stream_context, owner_ref, heartbeat_at_ms)
            end

          {:swarm_task_requests_changed, workspace_id} ->
            if stream_context[:swarm_task_requests] == true and
                 workspace_id == stream_context.workspace["id"] do
              case chunk_event(conn, "swarm_task_requests_invalidated", %{
                     "type" => "swarm_task_requests_invalidated"
                   }) do
                {:ok, conn} ->
                  task_list_sse_loop(
                    conn,
                    deadline_ms,
                    stream_context,
                    owner_ref,
                    heartbeat_at_ms
                  )

                _error ->
                  conn
              end
            else
              task_list_sse_loop(conn, deadline_ms, stream_context, owner_ref, heartbeat_at_ms)
            end

          {:sent_task_requests_changed, _user_id} ->
            if stream_context[:sent_task_requests] == true and
                 task_request_stream_domain(stream_context.workspace) == :personal do
              task_requests_invalidated(
                conn,
                deadline_ms,
                stream_context,
                owner_ref,
                heartbeat_at_ms
              )
            else
              task_list_sse_loop(conn, deadline_ms, stream_context, owner_ref, heartbeat_at_ms)
            end

          {:sent_task_requests_changed, _user_id, {:org, _org_id} = domain} ->
            if stream_context[:sent_task_requests] == true and
                 domain == task_request_stream_domain(stream_context.workspace) do
              task_requests_invalidated(
                conn,
                deadline_ms,
                stream_context,
                owner_ref,
                heartbeat_at_ms
              )
            else
              task_list_sse_loop(conn, deadline_ms, stream_context, owner_ref, heartbeat_at_ms)
            end

          {:team_colleagues_changed, org_id} ->
            if is_binary(org_id) and stream_context[:team_colleagues] == org_id do
              case chunk_event(conn, "team_colleagues_invalidated", %{
                     "type" => "team_colleagues_invalidated",
                     "group_id" => stream_context.group_id
                   }) do
                {:ok, conn} ->
                  task_list_sse_loop(
                    conn,
                    deadline_ms,
                    stream_context,
                    owner_ref,
                    heartbeat_at_ms
                  )

                _error ->
                  conn
              end
            else
              task_list_sse_loop(conn, deadline_ms, stream_context, owner_ref, heartbeat_at_ms)
            end

          {:team_org_changed, org_id} ->
            if is_binary(org_id) and stream_context[:team_org] == org_id do
              case chunk_event(conn, "team_org_invalidated", %{
                     "type" => "team_org_invalidated",
                     "group_id" => stream_context.group_id
                   }) do
                {:ok, conn} ->
                  task_list_sse_loop(
                    conn,
                    deadline_ms,
                    stream_context,
                    owner_ref,
                    heartbeat_at_ms
                  )

                _error ->
                  conn
              end
            else
              task_list_sse_loop(conn, deadline_ms, stream_context, owner_ref, heartbeat_at_ms)
            end

          {:task_requests_changed, workspace_id} ->
            if stream_context[:task_requests] == true and
                 workspace_id == stream_context.workspace["id"] do
              task_requests_invalidated(
                conn,
                deadline_ms,
                stream_context,
                owner_ref,
                heartbeat_at_ms
              )
            else
              task_list_sse_loop(conn, deadline_ms, stream_context, owner_ref, heartbeat_at_ms)
            end

          {:DOWN, ^owner_ref, :process, _owner_pid, _reason} when is_reference(owner_ref) ->
            conn

          {:DOWN, participant_ref, :process, _owner_pid, _reason} ->
            participants =
              Map.reject(stream_context.task_participants, fn {_id, participant} ->
                participant.owner_ref == participant_ref
              end)

            worker_sessions =
              stream_context
              |> Map.get(:worker_sessions, [])
              |> Enum.map(fn session ->
                if session.owner_ref == participant_ref do
                  %{session | owner_pid: nil, owner_ref: nil, status: nil}
                else
                  session
                end
              end)

            next =
              stream_context
              |> Map.put(:task_participants, participants)
              |> Map.put(:worker_sessions, worker_sessions)
              |> Map.put(:worker_retry_attempt, 0)
              |> schedule_worker_session_retry(now_ms)

            continue_task_participant_stream(conn, deadline_ms, next, owner_ref, heartbeat_at_ms)

          {:conversation_participant_status_changed, group_id, conversation_id, participant_id} ->
            next =
              update_task_participant(stream_context, group_id, conversation_id, participant_id)

            continue_task_participant_stream(conn, deadline_ms, next, owner_ref, heartbeat_at_ms)

          # The Task's sandbox said something new of itself: its run is read
          # again and sent with the statuses (`Comma.Conversations.list_events/4`).
          {:coding_sandbox_said, conversation_id} ->
            if conversation_id == :subscribed_device or
                 conversation_id == stream_context[:conversation_id] do
              next = Comma.Conversations.refresh_task_run(stream_context)

              continue_task_participant_stream(
                conn,
                deadline_ms,
                next,
                owner_ref,
                heartbeat_at_ms
              )
            else
              task_list_sse_loop(conn, deadline_ms, stream_context, owner_ref, heartbeat_at_ms)
            end

          # Workspace accounts changed (for example after subscription reauthorization):
          # re-check any subscription auth errors on this Task immediately.
          {:comma_station_profiles, :changed} ->
            case Comma.Conversations.recheck_subscription_auth(stream_context) do
              {next, true} ->
                continue_task_participant_stream(
                  conn,
                  deadline_ms,
                  next,
                  owner_ref,
                  heartbeat_at_ms
                )

              {next, false} ->
                task_list_sse_loop(conn, deadline_ms, next, owner_ref, heartbeat_at_ms)
            end

          _unrelated ->
            task_list_sse_loop(
              conn,
              deadline_ms,
              stream_context,
              owner_ref,
              heartbeat_at_ms
            )
        after
          timeout ->
            task_list_sse_loop(
              conn,
              deadline_ms,
              stream_context,
              owner_ref,
              heartbeat_at_ms
            )
        end
    end
  end

  defp continue_task_participant_stream(conn, deadline, context, owner_ref, heartbeat) do
    case chunk_task_participant_statuses(conn, context) do
      {:ok, conn, next_context} ->
        task_list_sse_loop(conn, deadline, next_context, owner_ref, heartbeat)

      _ ->
        conn
    end
  end

  defp chunk_task_list_invalidation(conn, stream_context, version)
       when is_binary(version) and version != "" do
    chunk_event(conn, "conversation_list_invalidated", %{
      "type" => "conversation_list_invalidated",
      "group_id" => stream_context[:group_id],
      "kind" => stream_context[:kind],
      "version" => version
    })
  end

  defp chunk_task_list_resync(
         conn,
         %{resync_required: true, version: version} = stream_context
       )
       when is_binary(version) and version != "" do
    chunk_event(conn, "conversation_list_resync_required", %{
      "type" => "conversation_list_resync_required",
      "group_id" => stream_context[:group_id],
      "kind" => stream_context[:kind],
      "version" => version
    })
  end

  defp comma_sse_loop(conn, deadline_ms, stream_context, draft_state, heartbeat_at_ms) do
    now_ms = SystemsClock.monotonic_time(:millisecond)

    cond do
      now_ms >= deadline_ms ->
        conn

      heartbeat_at_ms <= now_ms ->
        case chunk_heartbeat(conn) do
          {:ok, conn} ->
            comma_sse_loop(
              conn,
              deadline_ms,
              stream_context,
              draft_state,
              now_ms + comma_sse_heartbeat_ms()
            )

          _ ->
            conn
        end

      true ->
        timeout = min(deadline_ms - now_ms, heartbeat_at_ms - now_ms)

        SystemsClock.vreceive do
          {SalixWeb.EventStream, :draining} ->
            conn

          {:EXIT, _parent, :shutdown} = exit_message ->
            SalixWeb.EventStream.forward_shutdown(conn, exit_message)

          {:conversation_message_created, _group_id, _salix_id, message_id, _salix_seq} ->
            chunk_conversation_invalidation(
              conn,
              deadline_ms,
              stream_context,
              draft_state,
              heartbeat_at_ms,
              message_id
            )

          {:DOWN, owner_ref, :process, _owner_pid, _reason} ->
            cond do
              owner_ref == stream_context[:owner_ref] ->
                case chunk_event(conn, "conversation_invalidated", %{
                       "type" => "conversation_invalidated",
                       "conversation_id" => stream_context[:conversation_id]
                     }) do
                  {:ok, conn} -> conn
                  _ -> conn
                end

              owner_ref == stream_context[:participant_owner_ref] ->
                case chunk_participant_owner_unavailable(
                       conn,
                       stream_context,
                       draft_state
                     ) do
                  {:ok, conn} ->
                    stream_context =
                      Map.drop(stream_context, [
                        :participant_owner_pid,
                        :participant_owner_ref,
                        :participant_status,
                        :participant_activity,
                        :participant_public_status
                      ])

                    comma_sse_loop(conn, deadline_ms, stream_context, nil, heartbeat_at_ms)

                  _error ->
                    conn
                end

              true ->
                comma_sse_loop(conn, deadline_ms, stream_context, draft_state, heartbeat_at_ms)
            end

          {:conversation_participant_status_changed, group_id, source_conversation_id,
           participant_id} ->
            if group_id == get_in(stream_context, [:workspace, "default_group_id"]) and
                 source_conversation_id == stream_context[:source_conversation_id] and
                 participant_id == stream_context[:participant_id] do
              case Comma.Conversations.participant_status(stream_context) do
                {:ok, participant_status} ->
                  case chunk_participant_status(
                         conn,
                         participant_status,
                         stream_context,
                         draft_state
                       ) do
                    {:ok, conn, next_draft_state, next_public_status} ->
                      next_stream_context =
                        stream_context
                        |> Map.put(:participant_activity, participant_status["activity"])
                        |> Map.put(:participant_public_status, next_public_status)

                      comma_sse_loop(
                        conn,
                        deadline_ms,
                        next_stream_context,
                        next_draft_state,
                        heartbeat_at_ms
                      )

                    _error ->
                      conn
                  end

                {:error, _reason} ->
                  comma_sse_loop(conn, deadline_ms, stream_context, draft_state, heartbeat_at_ms)
              end
            else
              comma_sse_loop(conn, deadline_ms, stream_context, draft_state, heartbeat_at_ms)
            end

          {:comma_station_profiles, :changed} ->
            case stream_context[:participant_activity] do
              %{"state" => "error", "issue" => "subscription_authentication_required"} = activity ->
                next_public_status =
                  Comma.Conversations.public_participant_status(activity, stream_context)

                if next_public_status != nil and
                     next_public_status != stream_context[:participant_public_status] do
                  case chunk_event(conn, "participant_status", next_public_status) do
                    {:ok, conn} ->
                      comma_sse_loop(
                        conn,
                        deadline_ms,
                        Map.put(stream_context, :participant_public_status, next_public_status),
                        draft_state,
                        heartbeat_at_ms
                      )

                    _error ->
                      conn
                  end
                else
                  comma_sse_loop(conn, deadline_ms, stream_context, draft_state, heartbeat_at_ms)
                end

              _other ->
                comma_sse_loop(conn, deadline_ms, stream_context, draft_state, heartbeat_at_ms)
            end
        after
          timeout ->
            comma_sse_loop(conn, deadline_ms, stream_context, draft_state, heartbeat_at_ms)
        end
    end
  end

  defp chunk_conversation_invalidation(
         conn,
         deadline_ms,
         stream_context,
         draft_state,
         heartbeat_at_ms,
         message_id
       ) do
    event = %{
      "type" => "conversation_invalidated",
      "conversation_id" => stream_context[:conversation_id]
    }

    next_draft_state =
      case draft_state do
        %{response_identity: response_identity} when is_binary(response_identity) -> draft_state
        _legacy_or_missing_draft -> nil
      end

    conn_result =
      case Comma.Conversations.live_message_event(stream_context, message_id) do
        %{} = message_event ->
          with {:ok, conn} <- chunk_event(conn, "message", message_event) do
            chunk_event(conn, "conversation_invalidated", event)
          end

        nil ->
          chunk_event(conn, "conversation_invalidated", event)
      end

    case conn_result do
      {:ok, conn} ->
        # Conversation and Participant owners invalidate independently.
        # Preserve identified transient bookkeeping across a canonical refresh
        # until the exact Participant snapshot publishes its draft clear. The
        # client still reconciles the canonical transcript atomically.
        comma_sse_loop(
          conn,
          deadline_ms,
          stream_context,
          next_draft_state,
          heartbeat_at_ms
        )

      _ ->
        conn
    end
  end

  defp chunk_participant_status(conn, participant_status, stream_context, draft_state)
       when is_map(participant_status) do
    with {:ok, conn, public_status} <-
           chunk_participant_display_status(
             conn,
             participant_status["activity"],
             stream_context
           ),
         {:ok, conn} <-
           chunk_participant_activity(
             conn,
             participant_status["presentation_activity"],
             stream_context
           ),
         {:ok, conn, draft_state} <-
           chunk_participant_draft(
             conn,
             participant_status["draft"],
             stream_context,
             draft_state
           ) do
      {:ok, conn, draft_state, public_status}
    end
  end

  defp chunk_participant_status(conn, _participant_status, _stream_context, draft_state),
    do: {:ok, conn, draft_state, nil}

  defp chunk_participant_owner_unavailable(conn, stream_context, draft_state) do
    event = %{
      "type" => "participant_status_cleared",
      "conversation_id" => stream_context[:conversation_id],
      "participant_id" => stream_context[:participant_id],
      "reason" => "owner_unavailable"
    }

    with {:ok, conn} <- chunk_event(conn, "participant_status_cleared", event),
         {:ok, conn, nil} <-
           chunk_participant_draft(conn, nil, stream_context, draft_state) do
      {:ok, conn}
    end
  end

  defp chunk_participant_display_status(conn, activity, stream_context)
       when is_map(activity) do
    case Comma.Conversations.public_participant_status(activity, stream_context) do
      nil ->
        {:ok, conn, nil}

      public_status ->
        case chunk_event(conn, "participant_status", public_status) do
          {:ok, conn} -> {:ok, conn, public_status}
          error -> error
        end
    end
  end

  defp chunk_participant_display_status(conn, _activity, _stream_context), do: {:ok, conn, nil}

  defp chunk_participant_activity(conn, activity, stream_context) when is_map(activity) do
    case Comma.Conversations.public_activity(activity, stream_context) do
      nil -> {:ok, conn}
      public_activity -> chunk_event(conn, "activity", public_activity)
    end
  end

  defp chunk_participant_activity(conn, _activity, _stream_context), do: {:ok, conn}

  defp chunk_participant_draft(conn, draft, stream_context, nil) when is_map(draft) do
    chunk_started_participant_draft(
      conn,
      participant_draft_state(draft, stream_context),
      stream_context
    )
  end

  defp chunk_participant_draft(conn, draft, stream_context, current)
       when is_map(draft) and is_map(current) do
    case participant_draft_state(draft, stream_context, current) do
      nil ->
        cancel_participant_draft(conn, stream_context, current)

      %{response_identity: response_identity}
      when response_identity != current.response_identity ->
        with {:ok, conn, nil} <- cancel_participant_draft(conn, stream_context, current),
             {:ok, conn, next} <- chunk_participant_draft(conn, draft, stream_context, nil) do
          {:ok, conn, next}
        end

      next ->
        next = %{
          next
          | draft_id: current.draft_id,
            thread_root_message_id: current.thread_root_message_id
        }

        cond do
          next.revision <= current.revision ->
            {:ok, conn, current}

          next.text == current.text and next.ui == current.ui ->
            {:ok, conn, next}

          true ->
            delta = draft_delta_suffix(current.text, next.text)

            event =
              public_draft(
                next,
                stream_context,
                "message_draft_delta",
                "delta",
                delta
              )

            case chunk_event(conn, "message_draft_delta", event) do
              {:ok, conn} -> {:ok, conn, next}
              error -> error
            end
        end
    end
  end

  defp chunk_participant_draft(conn, _draft, stream_context, current)
       when is_map(current),
       do: cancel_participant_draft(conn, stream_context, current)

  defp chunk_participant_draft(conn, _draft, _stream_context, nil), do: {:ok, conn, nil}

  defp snapshot_participant_draft(nil, _stream_context), do: nil

  defp snapshot_participant_draft(draft_state, stream_context),
    do: public_draft(draft_state, stream_context, "message_draft_started", "started")

  defp chunk_started_participant_draft(conn, nil, _stream_context), do: {:ok, conn, nil}

  defp chunk_started_participant_draft(conn, draft_state, stream_context) do
    case chunk_event(
           conn,
           "message_draft_started",
           snapshot_participant_draft(draft_state, stream_context)
         ) do
      {:ok, conn} -> {:ok, conn, draft_state}
      error -> error
    end
  end

  defp cancel_participant_draft(conn, stream_context, draft_state) do
    event =
      public_draft(
        draft_state,
        stream_context,
        "message_draft_cancelled",
        "cancelled"
      )

    case chunk_event(conn, "message_draft_cancelled", event) do
      {:ok, conn} -> {:ok, conn, nil}
      error -> error
    end
  end

  @doc false
  def participant_draft_state(draft, stream_context, current \\ nil) do
    response_identity =
      Comma.Conversations.visible_reply_response_identity(draft["response_key"])

    source_message_ids = draft["source_message_ids"]
    revision = draft["revision"]
    text = draft["text"]

    canonical_source_message_ids =
      Comma.Conversations.canonical_source_message_ids(source_message_ids, stream_context)

    if is_binary(response_identity) and is_integer(revision) and revision > 0 and
         is_binary(text) and is_list(source_message_ids) and source_message_ids != [] and
         length(canonical_source_message_ids) == length(source_message_ids) do
      # Resolve thread_root_message_id at most once when a user_chat draft starts (0 DB reads per delta).
      thread_root_message_id =
        if stream_context[:kind] == "user_chat" do
          case current do
            %{response_identity: ^response_identity, thread_root_message_id: existing_root} ->
              existing_root

            _ ->
              Comma.Conversations.resolve_draft_thread_root_message_id(
                draft,
                canonical_source_message_ids,
                stream_context
              )
          end
        else
          nil
        end

      %{
        draft_id: "draft_" <> SystemsRuntime.Proc.uuid(),
        response_identity: response_identity,
        revision: revision,
        source_message_ids: canonical_source_message_ids,
        text: text,
        ui: if(is_map(draft["ui"]), do: draft["ui"], else: nil),
        thread_root_message_id: thread_root_message_id
      }
    end
  end

  defp public_draft(draft_state, stream_context, type, status, delta \\ nil) do
    %{
      "type" => type,
      "conversation_id" => stream_context[:conversation_id],
      "draft_id" => draft_state[:draft_id],
      "response_key" => draft_state[:response_identity],
      "revision" => draft_state[:revision],
      "status" => status,
      "text" => draft_state[:text],
      "ui" => draft_state[:ui],
      "delta" => delta,
      "source_message_ids" => draft_state[:source_message_ids],
      "thread_root_message_id" => draft_state[:thread_root_message_id]
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp draft_delta_suffix(previous, current)
       when is_binary(previous) and is_binary(current) do
    if String.starts_with?(current, previous) do
      binary_part(current, byte_size(previous), byte_size(current) - byte_size(previous))
    end
  end

  defp draft_delta_suffix(_previous, _current), do: nil

  defp chunk_heartbeat(conn), do: chunk(conn, ": heartbeat\n\n")

  defp monitor_stream_owners(stream_context) do
    stream_context
    |> monitor_stream_owner(:owner_pid, :owner_ref)
    |> monitor_stream_owner(:participant_owner_pid, :participant_owner_ref)
  end

  defp monitor_stream_owner(stream_context, pid_key, ref_key) do
    case stream_context[pid_key] do
      owner_pid when SystemsRuntime.Proc.is_process(owner_pid) ->
        Map.put(stream_context, ref_key, SystemsRuntime.Proc.monitor(owner_pid))

      _other ->
        stream_context
    end
  end

  defp chunk_events(conn, events), do: Enum.reduce_while(events, {:ok, conn}, &chunk_reduce/2)

  defp chunk_reduce(event, {:ok, conn}) do
    case chunk_event(conn, event_name(event), event) do
      {:ok, conn} -> {:cont, {:ok, conn}}
      other -> {:halt, other}
    end
  end

  defp chunk_event(conn, event, data),
    do: chunk(conn, "event: #{event}\ndata: #{Jason.encode!(data)}\n\n")

  defp event_name(%{"type" => type}) when is_binary(type), do: type
  defp event_name(_event), do: "event"

  defp comma_sse_wait_ms(value) do
    value
    |> parse_int(@default_comma_sse_wait_ms)
    |> max(0)
    |> min(@max_comma_sse_wait_ms)
  end

  defp task_list_sse_wait_ms(value) when value in [nil, ""], do: :infinity
  defp task_list_sse_wait_ms(value), do: comma_sse_wait_ms(value)

  defp comma_sse_stream_window_ms(nil, _wait_ms), do: @max_comma_sse_wait_ms
  defp comma_sse_stream_window_ms("", _wait_ms), do: @max_comma_sse_wait_ms
  defp comma_sse_stream_window_ms(_value, wait_ms), do: wait_ms

  defp comma_sse_heartbeat_ms do
    :comma_web
    |> SystemsRuntime.get_env(:comma_sse_heartbeat_ms, @default_comma_sse_heartbeat_ms)
    |> parse_int(@default_comma_sse_heartbeat_ms)
    |> max(1)
  end

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end

  defp send_telegram_callback_page(conn, success?, state, workspace_id, reason \\ nil) do
    {:ok, client} = billing_return_client(CommaWeb.TelegramOIDC.callback_environment(state))
    # Fixed app route only. The client re-reads the authorized Workspace; this
    # URL carries neither a token nor a claimed connection success.
    deep_link =
      "#{client.scheme}://telegram/return" <>
        if(is_binary(workspace_id),
          do: "?workspace_id=" <> URI.encode_www_form(workspace_id),
          else: ""
        )

    html =
      CommaWeb.TelegramCallbackPage.render(
        client,
        deep_link,
        success?,
        reason,
        "Telegram",
        CommaWeb.PageLocale.resolve(conn)
      )

    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header(
      "content-security-policy",
      CommaWeb.AppReturnPage.content_security_policy()
    )
    |> put_resp_content_type("text/html")
    |> send_resp(if(success?, do: 200, else: 400), html)
  end

  defp send_linear_callback_page(conn, success?, state, workspace_id, reason \\ nil) do
    {:ok, client} =
      billing_return_client(CommaWeb.LinearIntegration.callback_environment(state))

    deep_link =
      "#{client.scheme}://linear/return" <>
        if(is_binary(workspace_id),
          do: "?workspace_id=" <> URI.encode_www_form(workspace_id),
          else: ""
        )

    html =
      CommaWeb.TelegramCallbackPage.render(
        client,
        deep_link,
        success?,
        reason,
        "Linear",
        CommaWeb.PageLocale.resolve(conn)
      )

    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header(
      "content-security-policy",
      CommaWeb.AppReturnPage.content_security_policy()
    )
    |> put_resp_content_type("text/html")
    |> send_resp(if(success?, do: 200, else: 400), html)
  end

  defp send_billing_return_page(conn, environment, status) do
    zh = Comma.Locale.zh?(CommaWeb.PageLocale.resolve(conn))

    with {:ok, client} <- billing_return_client(environment),
         {:ok, result} <- billing_return_status(status, zh) do
      deep_link = "#{client.scheme}://billing/return?status=#{result.status}"

      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header(
        "content-security-policy",
        CommaWeb.AppReturnPage.content_security_policy()
      )
      |> put_resp_content_type("text/html")
      |> send_resp(200, billing_return_html(client, result, deep_link, zh))
    else
      :error -> send_error(conn, 400, :invalid_billing_return)
    end
  end

  defp billing_return_client("dev"),
    do: {:ok, %{environment: "Development", name: "Comma Dev", scheme: "comma-dev"}}

  defp billing_return_client("staging"),
    do: {:ok, %{environment: "Staging", name: "Comma Staging", scheme: "comma-staging"}}

  defp billing_return_client("prod"),
    do: {:ok, %{environment: "Production", name: "Comma", scheme: "comma"}}

  defp billing_return_client(_environment), do: :error

  defp billing_return_status("success", zh) do
    {:ok,
     %{
       detail:
         if(zh, do: "正在为你开通订阅或发放积分。", else: "Your subscription or credits are being activated."),
       status: "success",
       title: if(zh, do: "支付成功", else: "Payment successful")
     }}
  end

  defp billing_return_status("cancel", zh) do
    {:ok,
     %{
       detail: if(zh, do: "本次未完成支付。", else: "No payment was completed."),
       status: "cancel",
       title: if(zh, do: "已取消结账", else: "Checkout canceled")
     }}
  end

  defp billing_return_status("portal", zh) do
    {:ok,
     %{
       detail:
         if(zh,
           do: "请返回 Comma 查看最新账单状态。",
           else: "Return to Comma to view your latest billing status."
         ),
       status: "portal",
       title: if(zh, do: "账单已更新", else: "Billing updated")
     }}
  end

  defp billing_return_status("subscription", zh) do
    {:ok,
     %{
       detail:
         if(zh,
           do: "请返回 Comma 查看更新后的套餐和积分。",
           else: "Return to Comma to view your updated plan and credits."
         ),
       status: "subscription",
       title: if(zh, do: "订阅已更新", else: "Subscription updated")
     }}
  end

  defp billing_return_status(_status, _zh), do: :error

  defp billing_return_html(client, result, deep_link, zh) do
    environment =
      if zh,
        do: CommaWeb.PageLocale.environment(client.environment, true),
        else: "#{client.environment} environment"

    open = if zh, do: "打开 #{client.name}", else: "Open #{client.name}"

    opening =
      if zh,
        do: "正在自动打开 #{client.name}。此标签页将在 1.5 秒后关闭。",
        else: "Opening #{client.name} automatically. This tab will close after 1.5 seconds."

    """
    <!doctype html>
    <html lang="#{if zh, do: "zh-Hans", else: "en"}">
      <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>#{result.title} · #{client.name}</title>
        <style>
          :root { color-scheme: light dark; font-family: ui-sans-serif, -apple-system, BlinkMacSystemFont, "Segoe UI", "PingFang SC", "Microsoft YaHei", sans-serif; }
          body { align-items: center; background: Canvas; color: CanvasText; display: flex; justify-content: center; margin: 0; min-height: 100vh; padding: 24px; }
          main { border: 1px solid color-mix(in srgb, CanvasText 14%, transparent); border-radius: 22px; box-shadow: 0 18px 55px color-mix(in srgb, CanvasText 10%, transparent); box-sizing: border-box; max-width: 520px; padding: 38px; width: 100%; }
          .environment { color: color-mix(in srgb, CanvasText 58%, transparent); font-size: 13px; font-weight: 650; letter-spacing: .08em; margin: 0 0 18px; text-transform: uppercase; }
          h1 { font-size: 30px; letter-spacing: -.025em; margin: 0 0 12px; }
          p { color: color-mix(in srgb, CanvasText 68%, transparent); line-height: 1.55; margin: 0; }
          .opening { font-size: 14px; margin-top: 10px; }
          a { background: #2862ff; border-radius: 12px; color: white; display: block; font-weight: 650; margin-top: 28px; padding: 13px 18px; text-align: center; text-decoration: none; }
          a:hover { background: #1f52dd; }
        </style>
      </head>
      <body>
        <main>
          <p class="environment">#{environment}</p>
          <h1>#{result.title}</h1>
          <p>#{result.detail}</p>
          <p class="opening">#{opening}</p>
          <a id="comma-return" data-auto-return="true" href="#{deep_link}" aria-label="#{open}">#{open}</a>
        </main>
        #{CommaWeb.AppReturnPage.script()}
      </body>
    </html>
    """
  end

  defp auth_abuse_error(conn, {:challenge, reason, payload}) do
    send_json(conn, 428, Map.put(payload, "error", Atom.to_string(reason)))
  end

  defp auth_abuse_error(conn, {:error, {:rate_limited, retry_after}}),
    do: send_rate_limited(conn, retry_after)

  defp auth_abuse_error(conn, {:error, :rate_limited, retry_after}),
    do: send_rate_limited(conn, retry_after)

  defp auth_abuse_error(conn, {:error, reason})
       when reason in [:invalid_registration_continuation, :invalid_abuse_challenge],
       do: send_error(conn, 401, reason)

  defp auth_abuse_error(conn, {:error, :disabled}), do: send_error(conn, 403, :disabled)

  # `comma.auth.auto_create_users: false`: a provider login for an unknown
  # email is a policy refusal, never an outage.
  defp auth_abuse_error(conn, {:error, :signup_disabled}),
    do: send_error(conn, 403, :signup_disabled)

  defp auth_abuse_error(conn, {:error, reason})
       when reason in [
              :identity_conflict,
              :provider_already_linked,
              :google_link_changed,
              :apple_link_changed
            ],
       do: send_error(conn, 409, reason)

  defp auth_abuse_error(conn, _error), do: send_error(conn, 503, :auth_abuse_unavailable)

  defp apple_auth_error(conn, {:challenge, _reason, _payload} = challenge),
    do: auth_abuse_error(conn, challenge)

  defp apple_auth_error(conn, {:error, {:rate_limited, _retry_after}} = error),
    do: auth_abuse_error(conn, error)

  defp apple_auth_error(conn, {:error, :auth_abuse_unavailable} = error),
    do: auth_abuse_error(conn, error)

  defp apple_auth_error(conn, {:error, :apple_not_configured}) do
    send_json(conn, 503, %{
      error: "apple_not_configured",
      message:
        "Configure COMMA_APPLE_CLIENT_ID with the Sign in with Apple enabled iOS bundle identifier."
    })
  end

  defp apple_auth_error(conn, {:error, :rate_limited, retry_after}),
    do: send_rate_limited(conn, retry_after)

  defp apple_auth_error(conn, {:error, :provider_unavailable, retry_after}),
    do: send_unavailable(conn, :email_delivery_unavailable, retry_after)

  defp apple_auth_error(conn, {:error, reason})
       when reason in [
              :invalid_apple_attempt,
              :invalid_apple_credential,
              :invalid_verification_code
            ],
       do: send_error(conn, 401, reason)

  defp apple_auth_error(conn, {:error, :disabled}), do: send_error(conn, 403, :disabled)

  defp apple_auth_error(conn, {:error, :signup_disabled}),
    do: send_error(conn, 403, :signup_disabled)

  defp apple_auth_error(conn, {:error, reason})
       when reason in [:identity_conflict, :provider_already_linked, :apple_link_changed],
       do: send_error(conn, 409, reason)

  defp apple_auth_error(conn, {:error, :apple_email_required}) do
    send_json(conn, 400, %{
      error: "apple_email_required",
      message:
        "Use email sign in for this Apple account; a verified email is required for its first Comma login."
    })
  end

  defp apple_auth_error(conn, {:error, :apple_provider_unavailable}) do
    send_json(conn, 503, %{
      error: "apple_provider_unavailable",
      message:
        "Apple identity verification is unavailable. Start a new Sign in with Apple attempt and retry."
    })
  end

  defp apple_auth_error(conn, _error), do: send_error(conn, 503, :auth_unavailable)

  defp send_auth_result(conn, status, session, cookie_kind \\ :user)

  defp send_auth_result(conn, status, %{"token" => _token} = session, cookie_kind) do
    if CommaWeb.ClientSurface.cookie?(conn) do
      conn
      |> then(fn conn ->
        if cookie_kind == :panel,
          do: CommaWeb.SessionCookie.put_panel_session(conn, session),
          else: CommaWeb.SessionCookie.put_session(conn, session)
      end)
      |> send_json(status, %{
        "expires_at" => Map.fetch!(session, "expires_at"),
        "session_id" => Map.fetch!(session, "session_id"),
        "user" => Map.fetch!(session, "user")
      })
    else
      send_json(conn, status, session)
    end
  end

  defp send_auth_result(conn, status, result, _cookie_kind) do
    send_json(conn, status, result)
  end

  defp maybe_clear_web_session_cookie(conn) do
    if CommaWeb.ClientSurface.cookie?(conn) do
      CommaWeb.SessionCookie.clear(conn)
    else
      conn
    end
  end

  defp send_json_with_etag(conn, status, body) do
    etag = public_etag(body)

    conn =
      conn
      |> put_resp_header("etag", etag)
      |> put_resp_header("cache-control", "private, no-cache")

    if etag_matches?(conn, etag) do
      send_resp(conn, 304, "")
    else
      send_json(conn, status, body)
    end
  end

  defp public_etag(body) do
    digest =
      body
      |> stable_etag_representation()
      |> :erlang.term_to_binary([:deterministic])
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.url_encode64(padding: false)

    ~s("comma-#{digest}")
  end

  # `freshness.refreshed_at` records when Comma last observed the canonical Salix
  # representation. It is useful response metadata, but it is not a content
  # change: including it would turn every successful poll into a new ETag and
  # defeat the 304 contract.
  defp stable_etag_representation(value) when is_list(value),
    do: Enum.map(value, &stable_etag_representation/1)

  defp stable_etag_representation(value) when is_map(value) do
    Map.new(value, fn
      {key, freshness} when key in ["freshness", :freshness] and is_map(freshness) ->
        stable_freshness = Map.drop(freshness, ["refreshed_at", :refreshed_at])
        {key, stable_etag_representation(stable_freshness)}

      {key, nested} ->
        {key, stable_etag_representation(nested)}
    end)
  end

  defp stable_etag_representation(value), do: value

  defp etag_matches?(conn, etag) do
    conn
    |> get_req_header("if-none-match")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&String.trim/1)
    |> Enum.any?(&(&1 == etag or &1 == "*"))
  end

  defp auth_request_attrs(conn) do
    (conn.body_params || %{})
    |> Map.put("request_locale", Comma.Locale.resolve(nil, conn))
    |> Map.put("remote_ip", remote_ip_string(conn.remote_ip))
    |> Map.put("api_origin", SystemsRuntime.get_env(:salix_web, :public_base_url))
  end

  defp remote_ip_string(remote_ip) do
    case :inet.ntoa(remote_ip) do
      {:error, _reason} -> "unknown"
      address -> to_string(address)
    end
  end

  defp send_rate_limited(conn, retry_after, error \\ :rate_limited) do
    conn
    |> put_resp_header("retry-after", Integer.to_string(max(retry_after, 1)))
    |> send_error(429, error)
  end

  defp guest_web_only(conn, fun) do
    if CommaWeb.ClientSurface.web_cookie?(conn),
      do: fun.(conn),
      else: {:error, :guest_web_only}
  end

  defp send_guest_policy_result(result, conn) do
    case result do
      {:ok, policy} -> send_json(conn, 200, policy)
      {:error, :guest_policy_conflict} -> send_error(conn, 409, :guest_policy_conflict)
      {:error, :guest_tenant_required} -> send_error(conn, 422, :guest_tenant_required)
      {:error, :invalid_guest_policy} -> send_error(conn, 400, :invalid_guest_policy)
      {:error, reason} -> admin_command_error(conn, reason)
    end
  end

  defp seconds_until_utc_midnight do
    tomorrow = Date.utc_today() |> Date.add(1) |> DateTime.new!(~T[00:00:00], "Etc/UTC")
    DateTime.diff(tomorrow, SystemsClock.utc_now())
  end

  defp send_unavailable(conn, reason, retry_after) do
    conn
    |> put_resp_header("retry-after", Integer.to_string(max(retry_after, 1)))
    |> send_error(503, reason)
  end

  defp send_workspace_provisioning(conn) do
    retry_after = Comma.WorkspaceBootstrap.retry_after_seconds()

    conn
    |> put_resp_header("retry-after", Integer.to_string(retry_after))
    |> send_json(202, %{
      error: "workspace_provisioning",
      retry_after_seconds: retry_after
    })
  end

  # Clients released before the account language report their UI language on
  # Routine reads. It fills an account that has none, once; it never replaces
  # a language the account already has.
  defp adopt_client_locale(user, locale) do
    if Comma.Accounts.adopt_locale(user["id"], locale) == :adopted do
      %{"user_id" => user["id"]}
      |> Comma.Workers.RecommendationLanguageRefresh.new()
      |> then(&Oban.insert(Comma.Oban, &1))
    end

    :ok
  end

  defp send_profile_error(conn, reason)

  defp send_profile_error(conn, reason)
       when reason in [
              :avatar_required,
              :avatar_too_large,
              :invalid_avatar,
              :invalid_locale,
              :invalid_profile,
              :name_required,
              :name_too_long,
              :unsupported_avatar_type
            ],
       do: send_error(conn, 400, reason)

  defp send_profile_error(conn, :not_found), do: send_error(conn, 404, :not_found)

  defp send_profile_error(conn, reason)
       when reason in [:avatar_activation_conflict],
       do: send_error(conn, 409, reason)

  defp send_profile_error(conn, :avatar_storage_unavailable),
    do: send_error(conn, 503, :avatar_storage_unavailable)

  defp send_profile_error(conn, {:storage, _reason}),
    do: send_error(conn, 503, :avatar_storage_unavailable)

  defp send_profile_error(conn, _reason), do: send_error(conn, 500, :profile_unavailable)

  defp send_error(conn, _status, {:billing_unavailable, decision}) do
    {status, body} = CommaWeb.BillingErrors.billing_response(decision)
    send_json(conn, status, body)
  end

  defp send_error(conn, status, reason),
    do: send_json(conn, status, %{error: error_reason(reason)})

  defp error_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_reason(reason) when is_binary(reason), do: reason
  defp error_reason(_reason), do: "internal_error"

  defp parse_int(nil, default), do: default
  defp parse_int(value, _default) when is_integer(value), do: value

  defp parse_int(value, default) do
    case Integer.parse(to_string(value)) do
      {int, _} -> int
      :error -> default
    end
  end

  # The newest Message seq a client holds: a read or a stream's snapshot carries only those after it.
  defp conversation_resume_options(conn) do
    case Integer.parse(conn.query_params["after_seq"] || "") do
      {after_seq, ""} when after_seq >= 0 -> [after_seq: after_seq]
      _ -> []
    end
  end

  defp conversation_transcript_options(conn) do
    opts =
      case conn.query_params["message_limit"] do
        nil -> []
        value -> [message_limit: value |> parse_int(1_000) |> max(1) |> min(1_000)]
      end

    opts =
      case conn.query_params["scope"] do
        scope when scope in ["main", "all"] -> Keyword.put(opts, :scope, scope)
        _ -> opts
      end

    case parse_open_question_ids(conn) do
      [] -> opts
      ids -> Keyword.put(opts, :open_question_ids, ids)
    end
  end

  defp parse_open_question_ids(conn) do
    case conn.query_params["open_question_ids"] do
      raw when is_binary(raw) ->
        raw
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.uniq()
        |> Enum.take(200)

      _ ->
        []
    end
  end

  # A member reads the model each role follows by default only as the
  # platform's name (`SalixAgent.PlatformModels.name/0`), as
  # `SalixAgent.ModelChoice.public_json/1` says a platform tier: the platform's
  # underlying model, its id and its vendor stay in the Admin projection
  # (`Comma.Admin.get_user_workspace_agent_models/1`). A role with no default
  # stays nil.
  defp member_agent_models(%{"platform_defaults" => defaults} = result) when is_map(defaults) do
    Map.put(
      result,
      "platform_defaults",
      Map.new(defaults, fn {role, model} -> {role, comma_platform_model(model)} end)
    )
  end

  defp member_agent_models(result), do: result

  defp comma_platform_model(model) when is_map(model) do
    name = SalixAgent.PlatformModels.name()

    %{
      "scope" => "platform",
      "name" => name,
      "model" => name,
      "provider" => "comma",
      "model_display_name" => name,
      "model_vendor" => "comma",
      "model_icon" => "comma"
    }
  end

  defp comma_platform_model(model), do: model
end
