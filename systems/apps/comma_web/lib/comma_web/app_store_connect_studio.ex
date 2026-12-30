defmodule CommaWeb.AppStoreConnectStudio do
  @moduledoc """
  Thin BFF orchestrator for the App Store Connect Studio surface (TestFlight,
  ASO, App Review, Sales Reports, Xcode Cloud, App Info, IAP, and App Clips).

  Delegates all Apple API work to `SalixAgent.AppStoreConnect.*`, caches New Tab
  summary snapshots in `SummaryCache`, and formats localized copy in `SummaryFormatter`.
  Never exposes private keys or demo account passwords.
  """

  alias Comma.Workspaces
  alias CommaWeb.AppStoreConnectStudio.{SummaryCache, SummaryFormatter}
  alias Salix.Control.Plugins, as: SalixPlugins
  alias SalixAgent.AppStoreConnect.{Account, Client}

  @plugin_id "app-store-connect"
  @summary_cache_ttl_ms 90_000
  @summary_partial_cache_ttl_ms 15_000
  @summary_budget_ms 3_500

  @country_locales %{
    "us" => ["en-US", "en-GB", "en-AU"],
    "gb" => ["en-GB", "en-US"],
    "au" => ["en-AU", "en-GB", "en-US"],
    "ca" => ["en-CA", "en-US", "fr-CA"],
    "cn" => ["zh-Hans", "zh-Hant", "en-US"],
    "tw" => ["zh-Hant", "zh-Hans", "en-US"],
    "hk" => ["zh-Hant", "zh-Hans", "en-US"],
    "jp" => ["ja", "en-US"],
    "kr" => ["ko", "en-US"],
    "de" => ["de-DE", "en-US"],
    "fr" => ["fr-FR", "en-US"],
    "es" => ["es-ES", "es-MX", "en-US"],
    "mx" => ["es-MX", "es-ES", "en-US"],
    "br" => ["pt-BR", "en-US"],
    "it" => ["it", "en-US"]
  }

  # ---- Status, Default App & Connect ----

  def status(user, session, workspace_id) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id) do
      tenant_id = workspace["salix_tenant_id"]
      group_id = workspace["default_group_id"]
      enabled? = SalixPlugins.plugin_enabled?(tenant_id, group_id, @plugin_id)

      case asc_account_mod().get_active_account(tenant_id, group_id) do
        {:ok, account} ->
          ok_status? = account["status"] == "ok"
          has_vendor? = ok_status? and has_vendor_number?(tenant_id, group_id)
          apps = enrich_app_icons(account["discovered_apps"] || [])
          default_app_id = account["default_app_id"]
          default_app = Enum.find(apps, &(&1["id"] == default_app_id))

          {:ok,
           %{
             "plugin_enabled" => enabled?,
             "connected" => ok_status?,
             "needs_reauthorization" => not ok_status?,
             "has_vendor_number" => has_vendor?,
             "default_app_id" => default_app_id,
             "default_app_name" => account["default_app_name"],
             "default_bundle_id" => account["default_bundle_id"],
             "default_app_icon_url" => default_app && default_app["icon_url"],
             "apps" => apps
           }}

        {:error, :not_found} ->
          {:ok,
           %{
             "plugin_enabled" => enabled?,
             "connected" => false,
             "needs_reauthorization" => false,
             "has_vendor_number" => false,
             "default_app_id" => nil,
             "default_app_name" => nil,
             "default_bundle_id" => nil,
             "default_app_icon_url" => nil,
             "apps" => []
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def set_default_app(user, session, workspace_id, body) when is_map(body) do
    app_id = clean_str(body["app_id"])

    with {:ok, workspace} <- authorize_enabled(user, session, workspace_id),
         true <-
           is_binary(app_id) ||
             {:error, {:asc_invalid, "missing_app_id", "An app_id is required."}},
         {:ok, _updated} <-
           asc_account_mod().set_default_app(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             app_id
           ) do
      SummaryCache.invalidate_scope(workspace["salix_tenant_id"], workspace["default_group_id"])
      status(user, session, workspace_id)
    else
      {:error, :app_not_found} ->
        {:error,
         {:asc_invalid, "app_not_found",
          "That app was not found in the connected App Store Connect account."}}

      {:error, :not_found} ->
        {:error, :asc_not_connected}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def set_default_app(_, _, _, _), do: invalid_body()

  def connect(user, session, workspace_id, body) do
    body = if is_map(body), do: body, else: %{}

    with {:ok, workspace} <- authorize_enabled(user, session, workspace_id) do
      tenant_id = workspace["salix_tenant_id"]
      group_id = workspace["default_group_id"]
      reason = clean_str(body["reason"])

      already_satisfied? =
        case asc_account_mod().get_active_account(tenant_id, group_id) do
          {:ok, %{"status" => "ok"}} ->
            if reason == "vendor_number", do: has_vendor_number?(tenant_id, group_id), else: true

          _ ->
            false
        end

      if already_satisfied? do
        with {:ok, st} <- status(user, session, workspace_id),
             do: {:ok, Map.put(st, "status", "connected")}
      else
        request_id =
          clean_str(body["client_request_id"]) ||
            "asc-connect-#{workspace_id}-#{SystemsClock.system_time(:millisecond)}"

        prompt = connect_task_prompt(clean_str(body["locale"]) || "en", reason)

        with {:ok, router_agent_id} <- resolve_router_agent_id(group_id),
             {:ok, created} <-
               asc_task_starter_mod().start_from_window(
                 group_id,
                 router_agent_id,
                 user["id"],
                 request_id,
                 %{text: prompt}
               ) do
          conversation_id = created["conversation_id"]

          {:ok,
           %{
             "status" => "task_started",
             "workspace_id" => workspace_id,
             "group_id" => group_id,
             "task_id" => conversation_id,
             "conversation_id" => conversation_id
           }
           |> maybe_put_str("reason", reason)}
        else
          {:error, err} -> {:error, {:unavailable, err}}
        end
      end
    end
  end

  # ---- New Tab Summary ----

  def summary(user, session, workspace_id, query_params, accept_language \\ nil) do
    with_connected(user, session, workspace_id, fn workspace, creds ->
      with {:ok, app_id} <- resolve_app_id(query_params, creds.account) do
        cache_key = {workspace["salix_tenant_id"], workspace["default_group_id"], app_id}
        force_refresh? = query_params["refresh"] in ["1", "true", true]
        lang = SummaryFormatter.resolve_lang(accept_language, query_params, user)

        case if(force_refresh?, do: :miss, else: SummaryCache.get(cache_key)) do
          {:ok, snapshot} ->
            {:ok, SummaryFormatter.format_response(app_id, snapshot, lang, true)}

          :miss ->
            with {:ok, snapshot} <-
                   asc_client_mod().fetch_studio_summary(creds, app_id,
                     budget_ms: @summary_budget_ms,
                     receive_timeout: 3_000
                   ) do
              ttl =
                if snapshot[:partial],
                  do: @summary_partial_cache_ttl_ms,
                  else: @summary_cache_ttl_ms

              SummaryCache.put(cache_key, snapshot, ttl)
              {:ok, SummaryFormatter.format_response(app_id, snapshot, lang, false)}
            end
        end
      end
    end)
  end

  # ---- TestFlight ----

  def testflight(user, session, workspace_id, query_params) do
    with_connected(user, session, workspace_id, fn _ws, creds ->
      with {:ok, app_id} <- resolve_app_id(query_params, creds.account),
           {:ok, builds_res} <- asc_client_mod().list_builds(creds, app_id, limit: 30),
           {:ok, groups_res} <- asc_client_mod().list_beta_groups(creds, app_id, limit: 100),
           {:ok, testers_res} <- asc_client_mod().list_beta_testers(creds, app_id, limit: 100) do
        {:ok,
         %{
           "app_id" => app_id,
           "builds" => builds_res["builds"] || [],
           "beta_groups" => groups_res["beta_groups"] || [],
           "beta_testers" => testers_res["beta_testers"] || []
         }}
      end
    end)
  end

  def manage_testflight_build(user, session, workspace_id, body) when is_map(body) do
    with_connected_mutation(user, session, workspace_id, fn _ws, creds ->
      asc_client_mod().manage_testflight_build(creds, body)
    end)
  end

  def manage_testflight_build(_, _, _, _), do: invalid_body()

  def manage_beta_group(user, session, workspace_id, body) when is_map(body) do
    with_connected_mutation(user, session, workspace_id, fn _ws, creds ->
      if body["action"] == "create" do
        with {:ok, app_id} <- resolve_app_id(body, creds.account),
             do: asc_client_mod().manage_beta_group(creds, app_id, body)
      else
        app_id = clean_str(body["app_id"]) || clean_str(creds.account["default_app_id"]) || ""
        asc_client_mod().manage_beta_group(creds, app_id, body)
      end
    end)
  end

  def manage_beta_group(_, _, _, _), do: invalid_body()

  def manage_beta_testers(user, session, workspace_id, body) when is_map(body) do
    with_connected_mutation(user, session, workspace_id, fn _ws, creds ->
      with {:ok, app_id} <- resolve_app_id(body, creds.account),
           do: asc_client_mod().manage_beta_testers(creds, app_id, body)
    end)
  end

  def manage_beta_testers(_, _, _, _), do: invalid_body()

  # ---- ASO ----

  def aso(user, session, workspace_id, query_params) do
    with_connected(user, session, workspace_id, fn _ws, creds ->
      country = clean_str(query_params["country"]) || "us"
      explicit_kws = parse_keywords_param(query_params["keywords"])

      with {:ok, app_id} <- resolve_app_id(query_params, creds.account),
           {:ok, metadata} <- asc_client_mod().get_metadata(creds, app_id) do
        {keywords, keyword_source} =
          if explicit_kws == [],
            do: extract_metadata_keywords(metadata, country),
            else: {explicit_kws, %{"source" => "query"}}

        reviews = ok_or_nil(asc_client_mod().list_reviews(creds, app_id, limit: 50))
        analytics = ok_or_nil(asc_client_mod().get_analytics_summary(creds, app_id))

        store_listing =
          case asc_client_mod().public_market(%{
                 "action" => "lookup",
                 "app_id" => app_id,
                 "country" => country
               }) do
            {:ok, %{"results" => [first | _]}} -> first
            _ -> nil
          end

        category_rankings =
          studio_category_rankings(
            asc_client_mod().public_market(
              %{"action" => "category_rankings", "app_id" => app_id, "country" => country}
              |> maybe_put_str("genre_id", store_listing && store_listing["primary_genre_id"])
            )
          )

        keyword_ranks =
          if keywords != [] do
            bounded_kws = Enum.take(keywords, 10)
            kw_deadline = SystemsClock.monotonic_time(:millisecond) + 6_000

            ok_or_nil(
              asc_client_mod().public_market(
                %{
                  "action" => "keyword_ranks",
                  "app_id" => app_id,
                  "country" => country,
                  "keywords" => bounded_kws
                },
                deadline_ms: kw_deadline
              )
            )
          end

        {:ok,
         %{
           "app_id" => app_id,
           "country" => String.downcase(country),
           "metadata" => metadata,
           "reviews" => reviews,
           "analytics" => analytics,
           "store_listing" => store_listing,
           "category_rankings" => category_rankings,
           "keyword_source" => keyword_source,
           "keyword_ranks" => keyword_ranks
         }}
      end
    end)
  end

  # Studio uses one limit for both devices and treats every missing rank as a miss.
  defp studio_category_rankings({:ok, %{"limit" => limit} = result})
       when is_integer(limit) and limit > 0 do
    depth =
      Enum.reduce_while(~w(iphone ipad), limit, fn device, depth ->
        case result[device] do
          %{"chart_size" => size, "in_top_limit" => found} = chart
          when is_integer(size) and size > 0 and is_boolean(found) ->
            cond do
              Map.get(chart, "status", "ok") != "ok" -> {:halt, nil}
              not found and is_nil(chart["rank"]) -> {:cont, min(depth, size)}
              found and chart["rank"] in 1..size -> {:cont, depth}
              true -> {:halt, nil}
            end

          _ ->
            {:halt, nil}
        end
      end)

    if depth, do: Map.put(result, "limit", depth)
  end

  defp studio_category_rankings(_), do: nil

  def update_metadata(user, session, workspace_id, body) when is_map(body) do
    with_connected_mutation(user, session, workspace_id, fn _ws, creds ->
      with {:ok, app_id} <- resolve_app_id(body, creds.account),
           do: asc_client_mod().update_draft_metadata(creds, app_id, body)
    end)
  end

  def update_metadata(_, _, _, _), do: invalid_body()

  # ---- Store screenshots ----

  # What a screenshot file may be: what App Store Connect takes, at most 10 MiB, read from the upload's temporary file
  # only after its size is known.
  @max_screenshot_bytes 10 * 1024 * 1024

  def screenshots(user, session, workspace_id, query_params) do
    with_connected(user, session, workspace_id, fn _ws, creds ->
      with {:ok, app_id} <- resolve_app_id(query_params, creds.account) do
        asc_client_mod().list_screenshots(creds, app_id, screenshot_scope(query_params))
      end
    end)
  end

  def upload_screenshot(user, session, workspace_id, body) when is_map(body) do
    with_connected_mutation(user, session, workspace_id, fn _ws, creds ->
      with {:ok, app_id} <- resolve_app_id(body, creds.account),
           {:ok, file_name, bytes} <- read_screenshot_upload(body["file"]),
           display_type when is_binary(display_type) <-
             clean_str(body["display_type"]) || {:error, :invalid_display_type} do
        params =
          %{
            "display_type" => display_type,
            "file_name" => file_name,
            "file_bytes" => bytes,
            "locale" => clean_str(body["locale"]) || "en-US"
          }
          |> maybe_put_str("version_id", clean_str(body["version_id"]))
          |> maybe_put_str("version_localization_id", clean_str(body["version_localization_id"]))

        asc_client_mod().upload_screenshot(creds, app_id, params)
      end
    end)
  end

  def upload_screenshot(_, _, _, _), do: invalid_body()

  def delete_screenshot(user, session, workspace_id, screenshot_id, params) when is_map(params) do
    with_connected_mutation(user, session, workspace_id, fn _ws, creds ->
      with {:ok, app_id} <- resolve_app_id(params, creds.account),
           {:ok, _} <- asc_client_mod().delete_screenshot(creds, app_id, screenshot_id) do
        {:ok, %{"deleted" => true, "screenshot_id" => screenshot_id}}
      end
    end)
  end

  defp screenshot_scope(params) do
    [
      version_id: clean_str(params["version_id"]),
      version_localization_id: clean_str(params["version_localization_id"]),
      locale: clean_str(params["locale"])
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp read_screenshot_upload(%Plug.Upload{path: path, filename: filename}) do
    with {:ok, %{size: size}} <- File.stat(path),
         :ok <- screenshot_size(size),
         {:ok, bytes} <- File.read(path),
         :ok <- screenshot_image(bytes) do
      {:ok, screenshot_file_name(filename, bytes), bytes}
    else
      {:error, {:asc_invalid, _, _}} = error -> error
      {:error, _reason} -> invalid_screenshot()
    end
  end

  defp read_screenshot_upload(_), do: invalid_screenshot()

  defp screenshot_size(0), do: invalid_screenshot()

  defp screenshot_size(size) when size > @max_screenshot_bytes,
    do: {:error, {:asc_invalid, "file_too_large", "A screenshot can be at most 10 MB."}}

  defp screenshot_size(_size), do: :ok

  defp screenshot_image(<<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, _::binary>>), do: :ok
  defp screenshot_image(<<0xFF, 0xD8, 0xFF, _::binary>>), do: :ok
  defp screenshot_image(_bytes), do: invalid_screenshot()

  # The name Apple keeps: the file's own base name, bounded, with the extension its bytes say.
  defp screenshot_file_name(filename, bytes) do
    ext = if match?(<<0x89, "PNG", _::binary>>, bytes), do: ".png", else: ".jpg"

    base =
      (filename || "screenshot")
      |> Path.basename()
      |> Path.rootname()
      |> String.replace(~r/[^\p{L}\p{N}._ -]/u, "")
      |> String.slice(0, 120)

    if base == "", do: "screenshot" <> ext, else: base <> ext
  end

  defp invalid_screenshot,
    do: {:error, {:asc_invalid, "invalid_screenshot", "Upload a PNG or JPEG image."}}

  def reply_review(user, session, workspace_id, body) when is_map(body) do
    with_connected_mutation(user, session, workspace_id, fn _ws, creds ->
      if clean_str(body["action"]) == "delete" do
        case {clean_str(body["response_id"]), clean_str(body["review_id"])} do
          {response_id, _} when is_binary(response_id) ->
            asc_client_mod().delete_review_reply(creds, response_id)

          {_, review_id} when is_binary(review_id) ->
            with {:ok, resolved_id} <- asc_client_mod().get_review_response_id(creds, review_id),
                 do: asc_client_mod().delete_review_reply(creds, resolved_id)

          _ ->
            {:error, :invalid_response_id}
        end
      else
        review_id = clean_str(body["review_id"])
        response_body = body["response_body"]

        cond do
          not is_binary(review_id) -> {:error, :invalid_review_id}
          not is_binary(response_body) -> {:error, :empty_response_body}
          true -> asc_client_mod().reply_review(creds, review_id, response_body)
        end
      end
    end)
  end

  def reply_review(_, _, _, _), do: invalid_body()

  def enable_analytics(user, session, workspace_id, body) when is_map(body) do
    with_connected_mutation(user, session, workspace_id, fn _ws, creds ->
      with {:ok, app_id} <- resolve_app_id(body, creds.account),
           do:
             asc_client_mod().enable_analytics(
               creds,
               app_id,
               maybe_opt([], :access_type, clean_str(body["access_type"]))
             )
    end)
  end

  def enable_analytics(_, _, _, _), do: invalid_body()

  def keyword_ranks(user, session, workspace_id, body) when is_map(body) do
    with {:ok, workspace} <- authorize_enabled(user, session, workspace_id) do
      default_app_id =
        case asc_account_mod().get_active_account(
               workspace["salix_tenant_id"],
               workspace["default_group_id"]
             ) do
          {:ok, account} -> clean_str(account["default_app_id"])
          _ -> nil
        end

      params =
        body
        |> Map.put("action", "keyword_ranks")
        |> Map.update("keywords", [], fn
          list when is_list(list) -> Enum.take(list, 10)
          other -> other
        end)
        |> then(fn map ->
          if is_nil(clean_str(map["app_id"])) and is_nil(clean_str(map["bundle_id"])) and
               is_binary(default_app_id),
             do: Map.put(map, "app_id", default_app_id),
             else: map
        end)

      kw_deadline = SystemsClock.monotonic_time(:millisecond) + 6_000

      case asc_client_mod().public_market(params, deadline_ms: kw_deadline) do
        {:ok, res} -> {:ok, res}
        {:error, reason} -> {:error, map_client_error(reason)}
      end
    end
  end

  def keyword_ranks(_, _, _, _), do: invalid_body()

  # ---- App Review, Sales, Xcode Cloud, App Info, IAP, App Clips ----

  def app_review(user, session, workspace_id, query_params) do
    with_connected(user, session, workspace_id, fn _ws, creds ->
      with {:ok, app_id} <- resolve_app_id(query_params, creds.account) do
        opts =
          []
          |> maybe_opt(:platform, clean_str(query_params["platform"]))
          |> maybe_opt(:state, clean_str(query_params["state"]))
          |> maybe_opt(:version_id, clean_str(query_params["version_id"]))

        asc_client_mod().list_review_submissions(creds, app_id, opts)
      end
    end)
  end

  def manage_app_review(user, session, workspace_id, body) when is_map(body) do
    with_connected_mutation(user, session, workspace_id, fn _ws, creds ->
      if body["action"] == "create_submission" do
        with {:ok, app_id} <- resolve_app_id(body, creds.account),
             do: asc_client_mod().manage_review_submission(creds, app_id, body)
      else
        app_id = clean_str(body["app_id"]) || clean_str(creds.account["default_app_id"]) || ""
        asc_client_mod().manage_review_submission(creds, app_id, body)
      end
    end)
  end

  def manage_app_review(_, _, _, _), do: invalid_body()

  def sales_reports(user, session, workspace_id, query_params) do
    with_connected(user, session, workspace_id, fn _ws, creds ->
      vendor_number =
        clean_str(query_params["vendor_number"]) || clean_str(Map.get(creds, :vendor_number))

      if is_nil(vendor_number) do
        {:ok, %{"vendor_available" => false, "reason" => "sales_vendor_unavailable"}}
      else
        report_date = clean_str(query_params["report_date"])
        days = parse_positive_int(query_params["days"]) || if(is_nil(report_date), do: 30)
        app_id = clean_str(query_params["app_id"]) || clean_str(creds.account["default_app_id"])

        params =
          %{"vendor_number" => vendor_number}
          |> maybe_put_str("report_type", clean_str(query_params["report_type"]))
          |> maybe_put_str("report_sub_type", clean_str(query_params["report_sub_type"]))
          |> maybe_put_str("frequency", clean_str(query_params["frequency"]))
          |> maybe_put_str("report_date", report_date)
          |> maybe_put_str("end_date", clean_str(query_params["end_date"]))
          |> maybe_put_str("app_id", app_id)
          |> maybe_put_str("sku", clean_str(query_params["sku"]))
          |> then(fn map -> if is_integer(days), do: Map.put(map, "days", days), else: map end)

        with {:ok, report} <- asc_client_mod().get_sales_report(creds, params),
             do: {:ok, Map.put(report, "vendor_available", true)}
      end
    end)
  end

  def xcode_cloud(user, session, workspace_id, query_params) do
    with_connected(user, session, workspace_id, fn _ws, creds ->
      with {:ok, app_id} <- resolve_app_id(query_params, creds.account),
           do: asc_client_mod().list_ci_workflows(creds, app_id)
    end)
  end

  def ci_build_details(user, session, workspace_id, build_run_id, query_params \\ %{}) do
    with_connected(user, session, workspace_id, fn _ws, creds ->
      app_id =
        clean_str(Map.get(query_params || %{}, "app_id")) ||
          clean_str(creds.account["default_app_id"])

      asc_client_mod().get_ci_build_details(
        creds,
        to_string(build_run_id || ""),
        maybe_opt([], :app_id, app_id)
      )
    end)
  end

  def manage_ci_build(user, session, workspace_id, body) when is_map(body) do
    with_connected_mutation(user, session, workspace_id, fn _ws, creds ->
      asc_client_mod().manage_ci_build(creds, body)
    end)
  end

  def manage_ci_build(_, _, _, _), do: invalid_body()

  def app_info(user, session, workspace_id, query_params),
    do:
      with_app(user, session, workspace_id, query_params, &asc_client_mod().get_app_info(&1, &2))

  def iap(user, session, workspace_id, query_params),
    do: with_app(user, session, workspace_id, query_params, &asc_client_mod().list_iap(&1, &2))

  def app_clips(user, session, workspace_id, query_params),
    do:
      with_app(
        user,
        session,
        workspace_id,
        query_params,
        &asc_client_mod().list_app_clips(&1, &2)
      )

  def update_app_clip(user, session, workspace_id, body) when is_map(body) do
    with_connected_mutation(user, session, workspace_id, fn _ws, creds ->
      asc_client_mod().update_app_clip(creds, body)
    end)
  end

  def update_app_clip(_, _, _, _), do: invalid_body()

  # ---- Shared Auth, Error Mapping & Helpers ----

  defp with_app(user, session, workspace_id, params, fun) do
    with_connected(user, session, workspace_id, fn _ws, creds ->
      with {:ok, app_id} <- resolve_app_id(params, creds.account), do: fun.(creds, app_id)
    end)
  end

  defp authorize_enabled(user, session, workspace_id) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id) do
      if SalixPlugins.plugin_enabled?(
           workspace["salix_tenant_id"],
           workspace["default_group_id"],
           @plugin_id
         ),
         do: {:ok, workspace},
         else: {:error, :asc_plugin_disabled}
    end
  end

  defp with_connected(user, session, workspace_id, fun) do
    with {:ok, workspace} <- authorize_enabled(user, session, workspace_id) do
      tenant_id = workspace["salix_tenant_id"]
      group_id = workspace["default_group_id"]

      case asc_account_mod().load_credentials(tenant_id, group_id) do
        {:ok, creds} ->
          case fun.(workspace, creds) do
            {:ok, payload} ->
              {:ok, payload}

            {:error, reason} ->
              maybe_mark_auth_failed(tenant_id, group_id, creds, reason)
              {:error, map_client_error(reason)}
          end

        {:error, :not_found} ->
          {:error, :asc_not_connected}

        {:error, :reauthorization_required} ->
          {:error, :asc_reauthorization_required}

        {:error, reason} ->
          {:error, map_client_error(reason)}
      end
    end
  end

  defp with_connected_mutation(user, session, workspace_id, fun) do
    with_connected(user, session, workspace_id, fn workspace, creds ->
      with {:ok, payload} <- fun.(workspace, creds) do
        SummaryCache.invalidate_scope(workspace["salix_tenant_id"], workspace["default_group_id"])
        {:ok, payload}
      end
    end)
  end

  defp maybe_mark_auth_failed(tenant_id, group_id, creds, reason) do
    if reason == :unauthorized or match?({:partial_update, %{reason: :unauthorized}}, reason) do
      SummaryCache.invalidate_scope(tenant_id, group_id)
      mod = asc_account_mod()

      if function_exported?(mod, :mark_auth_failed, 3) do
        opts =
          []
          |> maybe_opt(:key_id, Map.get(creds, :key_id))
          |> maybe_opt(:binding_id, Map.get(creds, :binding_id))
          |> maybe_opt(:updated_at, Map.get(creds, :updated_at))

        _ = mod.mark_auth_failed(tenant_id, group_id, opts)
      end
    end

    :ok
  end

  defp has_vendor_number?(tenant_id, group_id) do
    case asc_account_mod().load_credentials(tenant_id, group_id) do
      {:ok, %{vendor_number: vn}} when is_binary(vn) and vn != "" -> true
      _ -> false
    end
  end

  defp map_client_error(:unauthorized), do: :asc_reauthorization_required

  defp map_client_error({:partial_update, %{reason: :unauthorized}}),
    do: :asc_reauthorization_required

  defp map_client_error(:forbidden),
    do: {:forbidden, "Your App Store Connect account lacks permission for this action."}

  defp map_client_error(:rate_limited), do: :rate_limited
  defp map_client_error(:not_found), do: :not_found

  defp map_client_error({:conflict, detail}),
    do: {:asc_conflict, detail || "App Store Connect rejected the change due to a conflict."}

  defp map_client_error(:version_app_mismatch),
    do: {:forbidden, "That item belongs to another app."}

  defp map_client_error(:version_not_editable),
    do:
      {:asc_invalid, "version_not_editable",
       "Only versions in Prepare for Submission or Developer Rejected can be edited."}

  defp map_client_error({:field_too_long, field, max_len, actual}),
    do:
      {:asc_invalid, "field_too_long", "Field #{field} exceeds the limit (#{actual}/#{max_len})."}

  defp map_client_error(:missing_app_id),
    do:
      {:asc_invalid, "missing_app_id",
       "No app is selected or discovered in this App Store Connect account."}

  defp map_client_error(:no_fields_to_update),
    do: {:asc_invalid, "no_fields_to_update", "Provide at least one field to update."}

  defp map_client_error(:invalid_action),
    do: {:asc_invalid, "invalid_action", "Unsupported action."}

  defp map_client_error(:invalid_email),
    do: {:asc_invalid, "invalid_email", "Provide a valid email address."}

  defp map_client_error(:missing_keywords),
    do: {:asc_invalid, "missing_keywords", "Provide at least one keyword to check."}

  defp map_client_error(:cancel_not_supported_by_apple),
    do:
      {:asc_invalid, "cancel_not_supported_by_apple",
       "Apple's App Store Connect API does not support canceling a running Xcode Cloud build. Cancel it in Xcode or App Store Connect."}

  defp map_client_error({:asc_invalid, _, _} = err), do: err

  defp map_client_error({:http_error, status, detail}),
    do:
      {:asc_invalid, "asc_http_#{status}", detail || "App Store Connect returned HTTP #{status}."}

  defp map_client_error(reason) when is_atom(reason),
    do: {:asc_invalid, Atom.to_string(reason), "App Store Connect request failed (#{reason})."}

  defp map_client_error(_reason), do: {:unavailable, :asc_request_failed}

  defp invalid_body,
    do: {:error, {:asc_invalid, "invalid_argument", "Request body must be a JSON object."}}

  defp resolve_app_id(params, account) do
    app_id = clean_str(params["app_id"]) || clean_str(account && account["default_app_id"])
    if is_binary(app_id), do: {:ok, app_id}, else: {:error, :missing_app_id}
  end

  defp ok_or_nil({:ok, val}), do: val
  defp ok_or_nil(_), do: nil

  defp parse_keywords_param(str) when is_binary(str),
    do: str |> String.split(~r/[,，]/) |> clean_kw_list()

  defp parse_keywords_param(list) when is_list(list),
    do: list |> Enum.filter(&is_binary/1) |> clean_kw_list()

  defp parse_keywords_param(_), do: []

  defp clean_kw_list(list),
    do:
      list |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq() |> Enum.take(20)

  defp extract_metadata_keywords(metadata, country) when is_map(metadata) do
    preferred = Map.get(@country_locales, String.downcase(country), ["en-US"])
    all_versions = List.wrap(metadata["versions"])

    live_versions = [
      metadata["live_version"]
      | Enum.filter(
          all_versions,
          &(is_map(&1) and &1["app_store_state"] in ~w(READY_FOR_SALE READY_FOR_DISTRIBUTION))
        )
    ]

    candidate_versions =
      (live_versions ++ [metadata["editable_version"] | all_versions])
      |> Enum.filter(&is_map/1)
      |> Enum.uniq_by(&(&1["id"] || &1))

    Enum.find_value(candidate_versions, {[], nil}, fn ver ->
      locs =
        ver
        |> Map.get("localizations", [])
        |> List.wrap()
        |> Enum.filter(
          &(is_map(&1) and is_binary(&1["keywords"]) and String.trim(&1["keywords"]) != "")
        )

      chosen =
        Enum.find_value(preferred, fn l -> Enum.find(locs, &(&1["locale"] == l)) end) ||
          List.first(locs)

      case chosen do
        %{"keywords" => kw_str} = loc when is_binary(kw_str) ->
          case parse_keywords_param(kw_str) do
            [] ->
              nil

            kws ->
              {kws,
               %{
                 "version_id" => ver["id"],
                 "version_string" => ver["version_string"],
                 "state" => ver["app_store_state"],
                 "locale" => loc["locale"]
               }}
          end

        _ ->
          nil
      end
    end)
  end

  defp extract_metadata_keywords(_, _), do: {[], nil}

  defp enrich_app_icons(apps) when is_list(apps) do
    ids = apps |> Enum.map(& &1["id"]) |> Enum.filter(&is_binary/1)
    mod = asc_client_mod()
    icon_deadline = SystemsClock.monotonic_time(:millisecond) + 1_500

    icons =
      cond do
        ids == [] ->
          %{}

        function_exported?(mod, :lookup_app_icons, 2) ->
          mod.lookup_app_icons(ids, deadline_ms: icon_deadline)

        function_exported?(mod, :lookup_app_icons, 1) ->
          mod.lookup_app_icons(ids)

        true ->
          %{}
      end

    Enum.map(apps, &Map.put(&1, "icon_url", Map.get(icons, &1["id"])))
  end

  defp enrich_app_icons(_), do: []

  defp resolve_router_agent_id(group_id) do
    case asc_group_directory_mod().get_group(group_id) do
      {:ok, %{"router_agent_id" => router}} when is_binary(router) and router != "" ->
        {:ok, router}

      {:ok, _} ->
        {:error, :no_router}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp connect_task_prompt(locale, "vendor_number") do
    if String.starts_with?(String.downcase(locale), "zh") do
      "帮我同步 App Store Connect 销售报告访问权限：请在浏览器中打开 https://appstoreconnect.apple.com/access/integrations/api 让我登录 Apple 账号，登录后重新调用 asc.connect_from_browser 刷新连接以读取销售报告数据。"
    else
      "Sync App Store Connect Sales Reports access for this workspace: open https://appstoreconnect.apple.com/access/integrations/api in Comma Browser so I can sign in with my Apple Account, then run asc.connect_from_browser to refresh the connection and capture sales reporting access."
    end
  end

  defp connect_task_prompt(locale, _reason) do
    if String.starts_with?(String.downcase(locale), "zh") do
      "帮我连接 App Store Connect：请在浏览器中打开 https://appstoreconnect.apple.com/access/integrations/api 让我登录 Apple 账号，登录后完成连接。"
    else
      "Connect App Store Connect for this workspace: open https://appstoreconnect.apple.com/access/integrations/api in Comma Browser so I can sign in with my Apple Account, then finish connecting."
    end
  end

  defp parse_positive_int(val) when is_integer(val) and val > 0, do: val

  defp parse_positive_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  defp parse_positive_int(_), do: nil

  defp maybe_opt(opts, _key, nil), do: opts
  defp maybe_opt(opts, key, val), do: Keyword.put(opts, key, val)

  defp maybe_put_str(map, _key, nil), do: map
  defp maybe_put_str(map, key, val) when is_binary(val), do: Map.put(map, key, val)

  defp clean_str(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp clean_str(_), do: nil

  defp asc_account_mod, do: SystemsRuntime.get_env(:salix_agent, :asc_account_mod, Account)
  defp asc_client_mod, do: SystemsRuntime.get_env(:salix_agent, :asc_client_mod, Client)

  defp asc_task_starter_mod,
    do: SystemsRuntime.get_env(:comma_web, :asc_task_starter_mod, SalixIM.ModelMentionTask)

  defp asc_group_directory_mod,
    do: SystemsRuntime.get_env(:comma_web, :asc_group_directory_mod, SalixIM.GroupDirectory)
end
