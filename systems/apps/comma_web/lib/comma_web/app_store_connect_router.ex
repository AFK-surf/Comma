defmodule CommaWeb.AppStoreConnectRouter do
  @moduledoc """
  Dedicated sub-router for App Store Connect Studio endpoints mounted at
  `/v1/comma/workspaces/:workspace_id/plugins/app-store-connect`.

  Inherits authentication (`CommaWeb.Auth`), CORS, and JSON parsing from
  `CommaWeb.Router`. Returns HTTP 409 (never 401) for `reauthorization_required`
  so clients do not treat an expired Apple credential as a revoked Comma session.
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

  Module.register_attribute(__MODULE__, :workspace_scoped_router, persist: true)
  @workspace_scoped_router true
  import CommaWeb.WorkspaceRoutes

  alias CommaWeb.AppStoreConnectStudio, as: Studio

  plug(:match)
  plug(:dispatch)

  get "/status", workspace_policy: :operation do
    handle(conn, fn user, session, ws -> Studio.status(user, session, ws) end)
  end

  get "/summary", workspace_policy: :operation do
    accept_lang = conn |> get_req_header("accept-language") |> List.first()

    handle(conn, fn user, session, ws ->
      Studio.summary(user, session, ws, conn.query_params, accept_lang)
    end)
  end

  post "/default-app", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.set_default_app(user, session, ws, conn.body_params)
    end)
  end

  post "/connect", workspace_policy: :operation do
    handle(conn, fn user, session, ws -> Studio.connect(user, session, ws, conn.body_params) end)
  end

  get "/testflight", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.testflight(user, session, ws, conn.query_params)
    end)
  end

  post "/testflight/builds", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.manage_testflight_build(user, session, ws, conn.body_params)
    end)
  end

  post "/testflight/groups", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.manage_beta_group(user, session, ws, conn.body_params)
    end)
  end

  post "/testflight/testers", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.manage_beta_testers(user, session, ws, conn.body_params)
    end)
  end

  get "/aso", workspace_policy: :operation do
    handle(conn, fn user, session, ws -> Studio.aso(user, session, ws, conn.query_params) end)
  end

  post "/aso/metadata", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.update_metadata(user, session, ws, conn.body_params)
    end)
  end

  get "/aso/screenshots", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.screenshots(user, session, ws, conn.query_params)
    end)
  end

  # A multipart body (`file`), parsed by `CommaWeb.Router` within its 11 MB bound; its fields in the query.
  post "/aso/screenshots", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.upload_screenshot(user, session, ws, conn.params)
    end)
  end

  delete "/aso/screenshots/:screenshot_id", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.delete_screenshot(user, session, ws, screenshot_id, conn.query_params)
    end)
  end

  post "/aso/reviews/reply", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.reply_review(user, session, ws, conn.body_params)
    end)
  end

  post "/aso/analytics/enable", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.enable_analytics(user, session, ws, conn.body_params)
    end)
  end

  post "/aso/keyword-ranks", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.keyword_ranks(user, session, ws, conn.body_params)
    end)
  end

  get "/app-review", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.app_review(user, session, ws, conn.query_params)
    end)
  end

  post "/app-review", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.manage_app_review(user, session, ws, conn.body_params)
    end)
  end

  get "/sales-reports", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.sales_reports(user, session, ws, conn.query_params)
    end)
  end

  get "/xcode-cloud", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.xcode_cloud(user, session, ws, conn.query_params)
    end)
  end

  get "/xcode-cloud/builds/:build_run_id", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.ci_build_details(user, session, ws, build_run_id, conn.query_params)
    end)
  end

  post "/xcode-cloud/builds", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.manage_ci_build(user, session, ws, conn.body_params)
    end)
  end

  get "/app-info", workspace_policy: :operation do
    handle(conn, fn user, session, ws -> Studio.app_info(user, session, ws, conn.query_params) end)
  end

  get "/iap", workspace_policy: :operation do
    handle(conn, fn user, session, ws -> Studio.iap(user, session, ws, conn.query_params) end)
  end

  get "/app-clips", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.app_clips(user, session, ws, conn.query_params)
    end)
  end

  post "/app-clips", workspace_policy: :operation do
    handle(conn, fn user, session, ws ->
      Studio.update_app_clip(user, session, ws, conn.body_params)
    end)
  end

  match _ do
    send_json(conn, 404, %{error: "not_found"})
  end

  # ---- Auth & Error Response Helpers ----

  defp handle(conn, fun) do
    case {conn.assigns[:comma_user], conn.assigns[:comma_session]} do
      {user, session} when is_map(user) and is_map(session) ->
        if session["restricted"] == true do
          send_json(conn, 403, %{error: "forbidden"})
        else
          workspace_id = conn.path_params["workspace_id"]

          case fun.(user, session, workspace_id) do
            {:ok, data} -> send_json(conn, 200, data)
            {:error, reason} -> asc_error(conn, reason)
          end
        end

      _ ->
        send_json(conn, 401, %{error: "unauthorized"})
    end
  end

  defp asc_error(conn, :asc_plugin_disabled),
    do:
      send_json(conn, 403, %{
        error: "plugin_disabled",
        code: "plugin_disabled",
        message: "Install App Store Connect in this Workspace first."
      })

  defp asc_error(conn, :asc_not_connected),
    do:
      send_json(conn, 409, %{
        error: "not_connected",
        code: "not_connected",
        message: "Sign in to App Store Connect first."
      })

  # Always HTTP 409 (never 401) so client core does not sign out the Comma user.
  defp asc_error(conn, :asc_reauthorization_required),
    do:
      send_json(conn, 409, %{
        error: "reauthorization_required",
        code: "reauthorization_required",
        message: "App Store Connect session expired. Sign in again."
      })

  defp asc_error(conn, {:asc_conflict, message}),
    do: send_json(conn, 409, %{error: "conflict", code: "conflict", message: message})

  defp asc_error(conn, {:asc_invalid, code, message}),
    do: send_json(conn, 422, %{error: code, code: code, message: message})

  defp asc_error(conn, :forbidden), do: send_json(conn, 403, %{error: "forbidden"})

  defp asc_error(conn, {:forbidden, message}),
    do: send_json(conn, 403, %{error: "forbidden", message: message})

  defp asc_error(conn, :not_found), do: send_json(conn, 404, %{error: "not_found"})
  defp asc_error(conn, :rate_limited), do: send_json(conn, 429, %{error: "rate_limited"})
  defp asc_error(conn, {:unavailable, _}), do: send_json(conn, 503, %{error: "unavailable"})
  defp asc_error(conn, _reason), do: send_json(conn, 500, %{error: "internal_error"})

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
