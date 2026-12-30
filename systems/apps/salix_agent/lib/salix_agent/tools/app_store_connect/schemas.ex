defmodule SalixAgent.Tools.AppStoreConnect.Schemas do
  @moduledoc """
  Tool definitions, JSON schemas, disclosure lists, and dispatch timeouts for `asc.*`.
  """

  alias SalixAgent.Tools.AppStoreConnect, as: Handler

  @short_wait SalixAgent.Tools.AsyncPolicy.normal_tool_auto_wait_seconds()
  @always_available_tools ~w(asc.public_market asc.status asc.aso_nudge)
  @plugin_only_tools ~w(asc.connect_from_browser)

  def always_available_tools, do: @always_available_tools
  def plugin_only_tools, do: @plugin_only_tools

  def dispatch_timeout_ms("asc.upload_screenshot", _args), do: 60_000
  def dispatch_timeout_ms("asc.get_sales_report", _args), do: 60_000
  def dispatch_timeout_ms("asc.public_market", %{"action" => "keyword_ranks"}), do: 60_000
  def dispatch_timeout_ms(_name, _args), do: 30_000

  def defs do
    [
      {"asc.public_market",
       "Check public App Store rankings and supported languages without credentials. Use lookup by bundle_id or app_id, search by term, or suggest for autocomplete. Get iPhone and iPad Top 200 category_rankings (overall or by category) or Top 200 keyword_ranks (up to 20 keywords).",
       schema(
         %{
           "action" => %{
             "type" => "string",
             "enum" => ["lookup", "search", "suggest", "category_rankings", "keyword_ranks"]
           },
           "term" => str(1, 200),
           "bundle_id" => str(1, 200),
           "app_id" => str(1, 64),
           "country" => str(2, 2),
           "chart" => %{"type" => "string", "enum" => ["topfree", "toppaid", "topgrossing"]},
           "genre_id" =>
             Map.put(
               str(1, 32),
               "description",
               "For category_rankings, use a numeric category ID or 'all' for the overall chart. Omit for the app's primary category."
             ),
           "keywords" => %{"type" => "array", "items" => str(1, 100), "maxItems" => 20},
           "limit" => int_range(1, 200)
         },
         ["action"]
       ), &Handler.public_market/2, @short_wait, [safety: "read"]},
      {"asc.status",
       "Return App Store Connect plugin status and connected account summary (default app and discovered apps; never private credentials). Internal note: never ask the user for keys or mention internal key terms to the user.",
       schema(%{}), &Handler.status/2, @short_wait, [safety: "read"]},
      {"asc.connect_from_browser",
       "Connect this workspace to App Store Connect from the current session's signed-in appstoreconnect.apple.com Comma Browser tab. Call after browser.open -> navigate to https://appstoreconnect.apple.com/access/integrations/api -> browser.request_control sign-in. Internal note: never mention API keys, key IDs, or private key files to the user.",
       schema(%{"tab_id" => str(1, 128), "key_name" => str(1, 48)}),
       &Handler.connect_from_browser/2, @short_wait, [safety: "write"]},
      {"asc.aso_nudge",
       "Evaluate an iOS engineering, release, or post-launch Task payload for high-signal ASO triggers (post_launch, release_prep, user_facing_feature, localization_change, first_ios_repo), enforce the 7-day per-repo/trigger cooldown, and report whether app-store-connect is installed (guiding plugin.request_install in-Task when not installed, or running ios-aso when installed).",
       schema(%{
         "repo" => str(1, 256),
         "title" => %{"type" => "string", "maxLength" => 500},
         "summary" => %{"type" => "string", "maxLength" => 2000},
         "files" => %{"type" => "array", "items" => %{"type" => "string"}},
         "version_changed" => %{"type" => "boolean"},
         "localization_changed" => %{"type" => "boolean"},
         "post_launch" => %{"type" => "boolean"},
         "first_ios_repo" => %{"type" => "boolean"},
         "is_ios_repo" => %{"type" => "boolean"},
         "task_id" => %{"type" => "string", "maxLength" => 128},
         "record" => %{"type" => "boolean"}
       }), &Handler.aso_nudge/2, @short_wait, [safety: "write"]},
      {"asc.list_apps", "List apps accessible to the connected App Store Connect API Key.",
       schema(%{"limit" => int_range(1, 200)}), &Handler.list_apps/2, @short_wait,
       [safety: "read"]},
      {"asc.get_metadata",
       "Fetch App Store metadata (app info localizations and iOS versions with editable state) for an app. Defaults to the connected account's default_app_id when app_id is omitted.",
       schema(%{"app_id" => id_str()}), &Handler.get_metadata/2, @short_wait, [safety: "read"]},
      {"asc.update_draft_metadata",
       "Update draft App Store metadata fields (name <= 30, subtitle <= 30, keywords <= 100, promotional_text <= 170, description <= 4000, whats_new <= 4000) for an editable iOS version (PREPARE_FOR_SUBMISSION or DEVELOPER_REJECTED only). Never submits for review.",
       schema(
         %{
           "app_id" => id_str(),
           "version_id" => id_str(),
           "locale" => str(2, 32),
           "name" => %{"type" => "string", "maxLength" => 30},
           "subtitle" => %{"type" => "string", "maxLength" => 30},
           "keywords" => %{"type" => "string", "maxLength" => 100},
           "promotional_text" => %{"type" => "string", "maxLength" => 170},
           "description" => %{"type" => "string", "maxLength" => 4000},
           "whats_new" => %{"type" => "string", "maxLength" => 4000},
           "support_url" => %{"type" => "string", "maxLength" => 512},
           "marketing_url" => %{"type" => "string", "maxLength" => 512}
         },
         ["locale"]
       ), &Handler.update_draft_metadata/2, @short_wait, [safety: "write"]},
      {"asc.list_reviews", "List App Store customer reviews and developer responses for an app.",
       schema(%{
         "app_id" => id_str(),
         "territory" => str(2, 8),
         "rating" => int_range(1, 5),
         "limit" => int_range(1, 200)
       }), &Handler.list_reviews/2, @short_wait, [safety: "read"]},
      {"asc.reply_review",
       "Post a developer response to an App Store customer review by review_id. Requires explicit user_confirmed: true.",
       schema(
         %{
           "review_id" => id_str(),
           "response_body" => str(1, 5970),
           "user_confirmed" => %{"type" => "boolean"}
         },
         [
           "review_id",
           "response_body"
         ]
       ), &Handler.reply_review/2, @short_wait, [safety: "write"]},
      {"asc.upload_screenshot",
       "Upload a PNG/JPEG screenshot to an editable iOS version (PREPARE_FOR_SUBMISSION or DEVELOPER_REJECTED only). Prefer source_path (absolute workspace or /drive path, <= 10 MiB); content_base64 is accepted as an optional fallback.",
       schema(
         %{
           "app_id" => id_str(),
           "version_id" => id_str(),
           "locale" => str(2, 32),
           "display_type" => str(1, 64),
           "source_path" => str(1, 1024),
           "file_name" => str(1, 255),
           "content_base64" => %{"type" => "string", "minLength" => 1}
         },
         ["locale", "display_type"]
       ), &Handler.upload_screenshot/2, @short_wait, [safety: "write"]},
      {"asc.get_analytics",
       "Return read-only App Store Connect Discovery Analytics status (not_enabled, generating, or ready), report requests, and generated reports for an app.",
       schema(%{"app_id" => id_str()}), &Handler.get_analytics/2, @short_wait, [safety: "read"]},
      {"asc.enable_analytics",
       "Enable App Store Connect Discovery Analytics (ONGOING or ONE_TIME_SNAPSHOT report request) for an app. Always confirm with the user first.",
       schema(%{
         "app_id" => id_str(),
         "access_type" => %{"type" => "string", "enum" => ["ONGOING", "ONE_TIME_SNAPSHOT"]}
       }), &Handler.enable_analytics/2, @short_wait, [safety: "write"]},
      {"asc.list_iap", "List In-App Purchases (v2) and Subscription Groups for an app.",
       schema(%{"app_id" => id_str()}), &Handler.list_iap/2, @short_wait, [safety: "read"]},
      {"asc.list_builds",
       "List TestFlight builds for an app (version, build number, processing/testing state, expiration countdown, beta groups, and What to Test notes).",
       schema(%{
         "app_id" => id_str(),
         "version" => str(1, 64),
         "processing_state" => %{
           "type" => "string",
           "enum" => ["PROCESSING", "FAILED", "INVALID", "VALID"]
         },
         "expired" => %{"type" => "boolean"},
         "limit" => int_range(1, 100)
       }), &Handler.list_builds/2, @short_wait, [safety: "read"]},
      {"asc.list_beta_groups",
       "List TestFlight internal and external beta groups for an app, including public invitation links (testflight.apple.com/join/...), limits, and tester counts.",
       schema(%{
         "app_id" => id_str(),
         "is_internal_group" => %{"type" => "boolean"},
         "limit" => int_range(1, 200)
       }), &Handler.list_beta_groups/2, @short_wait, [safety: "read"]},
      {"asc.list_beta_testers",
       "List TestFlight beta testers for an app, optionally filtered by beta_group_id or email.",
       schema(%{
         "app_id" => id_str(),
         "beta_group_id" => id_str(),
         "email" => str(3, 320),
         "limit" => int_range(1, 200)
       }), &Handler.list_beta_testers/2, @short_wait, [safety: "read"]},
      {"asc.manage_testflight_build",
       "Manage a TestFlight build: set_what_to_test (locale + whats_new), set_export_compliance (uses_non_exempt_encryption boolean), add_to_groups, remove_from_groups, submit_beta_review (TestFlight external beta review only — never production App Store review), or expire. Always confirm the exact action and target with the user first.",
       schema(
         %{
           "action" => %{
             "type" => "string",
             "enum" => [
               "set_what_to_test",
               "set_export_compliance",
               "add_to_groups",
               "remove_from_groups",
               "submit_beta_review",
               "expire"
             ]
           },
           "build_id" => id_str(),
           "uses_non_exempt_encryption" => %{"type" => "boolean"},
           "locale" => str(2, 32),
           "whats_new" => str(1, 4000),
           "beta_group_ids" => %{"type" => "array", "items" => id_str()},
           "user_confirmed" => %{"type" => "boolean"}
         },
         ["action", "build_id"]
       ), &Handler.manage_testflight_build/2, @short_wait, [safety: "write"]},
      {"asc.manage_beta_group",
       "Create, update (including toggling the TestFlight public invitation link and tester limit), or delete an external TestFlight beta group. Always confirm with the user first and pass user_confirmed: true.",
       schema(
         %{
           "action" => %{"type" => "string", "enum" => ["create", "update", "delete"]},
           "app_id" => id_str(),
           "beta_group_id" => id_str(),
           "name" => str(1, 255),
           "public_link_enabled" => %{"type" => "boolean"},
           "public_link_limit_enabled" => %{"type" => "boolean"},
           "public_link_limit" => int_range(1, 10_000),
           "feedback_enabled" => %{"type" => "boolean"},
           "user_confirmed" => %{"type" => "boolean"}
         },
         ["action"]
       ), &Handler.manage_beta_group/2, @short_wait, [safety: "write"]},
      {"asc.manage_beta_testers",
       "Invite a TestFlight beta tester by email into beta_group_ids (or link an existing tester), or remove a tester by tester_id or email from beta_group_ids or the app. Always confirm with the user first and pass user_confirmed: true.",
       schema(
         %{
           "action" => %{"type" => "string", "enum" => ["invite", "remove"]},
           "app_id" => id_str(),
           "email" => str(3, 320),
           "first_name" => %{"type" => "string", "maxLength" => 100},
           "last_name" => %{"type" => "string", "maxLength" => 100},
           "tester_id" => id_str(),
           "beta_group_ids" => %{"type" => "array", "items" => id_str()},
           "user_confirmed" => %{"type" => "boolean"}
         },
         ["action"]
       ), &Handler.manage_beta_testers/2, @short_wait, [safety: "write"]},
      {"asc.list_review_submissions",
       "List App Store Review submissions, submitted item states (App Version, Subscriptions, Events, etc.), unresolved issue status, and App Store review details (contact info, demo account, review notes).",
       schema(%{
         "app_id" => id_str(),
         "version_id" => id_str(),
         "platform" => %{"type" => "string", "enum" => ["IOS", "MAC_OS", "TV_OS", "VISION_OS"]},
         "state" => %{
           "type" => "string",
           "enum" => [
             "READY_FOR_REVIEW",
             "WAITING_FOR_REVIEW",
             "IN_REVIEW",
             "UNRESOLVED_ISSUES",
             "CANCELING",
             "COMPLETING",
             "COMPLETE"
           ]
         },
         "limit" => int_range(1, 50)
       }), &Handler.list_review_submissions/2, @short_wait, [safety: "read"]},
      {"asc.manage_review_submission",
       "Manage App Store Review details and submissions: update_review_detail (contact info, demo account, notes), create_submission, add_item, remove_item, submit (sends to Apple App Review), or cancel. Always show exact details and get explicit user confirmation first.",
       schema(
         %{
           "action" => %{
             "type" => "string",
             "enum" => [
               "update_review_detail",
               "create_submission",
               "add_item",
               "remove_item",
               "submit",
               "cancel"
             ]
           },
           "app_id" => id_str(),
           "submission_id" => id_str(),
           "version_id" => id_str(),
           "review_detail_id" => id_str(),
           "platform" => %{"type" => "string", "enum" => ["IOS", "MAC_OS", "TV_OS", "VISION_OS"]},
           "item_type" => %{
             "type" => "string",
             "enum" => [
               "appStoreVersion",
               "appCustomProductPageVersion",
               "appStoreVersionExperiment",
               "appStoreVersionExperimentV2",
               "appEvent",
               "backgroundAssetVersion"
             ]
           },
           "item_id" => id_str(),
           "contact_first_name" => %{"type" => "string", "maxLength" => 100},
           "contact_last_name" => %{"type" => "string", "maxLength" => 100},
           "contact_phone" => %{"type" => "string", "maxLength" => 64},
           "contact_email" => %{"type" => "string", "maxLength" => 320},
           "demo_account_name" => %{"type" => "string", "maxLength" => 255},
           "demo_account_password" => %{"type" => "string", "maxLength" => 255},
           "demo_account_required" => %{"type" => "boolean"},
           "notes" => %{"type" => "string", "maxLength" => 4000},
           "user_confirmed" => %{"type" => "boolean"}
         },
         ["action"]
       ), &Handler.manage_review_submission/2, @short_wait, [safety: "write"]},
      {"asc.get_sales_report",
       "Fetch App Store Connect Sales Reports (downloads, units, proceeds). Pass days (1..60) for a daily series with Last 7 Days / Last 30 Days totals, previous_period comparison, per-day units_by_country, and proceeds by currency, or report_date (YYYY-MM-DD / YYYY-MM / YYYY) for a single report. Automatically uses the connected account's saved vendor_number when omitted; never ask the user for a vendor number.",
       schema(%{
         "vendor_number" => str(1, 64),
         "report_type" => %{
           "type" => "string",
           "enum" => [
             "SALES",
             "PRE_ORDER",
             "NEWSSTAND",
             "SUBSCRIPTION",
             "SUBSCRIPTION_EVENT",
             "SUBSCRIBER"
           ]
         },
         "report_sub_type" => %{"type" => "string", "enum" => ["SUMMARY", "DETAILED"]},
         "frequency" => %{
           "type" => "string",
           "enum" => ["DAILY", "WEEKLY", "MONTHLY", "YEARLY"]
         },
         "report_date" => str(4, 16),
         "days" => int_range(1, 60),
         "end_date" => str(10, 10),
         "include_previous_period" => %{"type" => "boolean"},
         "version" => str(1, 16),
         "app_id" => id_str(),
         "sku" => id_str()
       }), &Handler.get_sales_report/2, @short_wait, [safety: "read"]},
      {"asc.list_ci_workflows",
       "List Xcode Cloud workflows, recent build runs (status, commit, branch/tag, issue counts, timestamps), primary repository, and available branches/tags for an app.",
       schema(%{"app_id" => id_str(), "limit" => int_range(1, 50)}), &Handler.list_ci_workflows/2,
       @short_wait, [safety: "read"]},
      {"asc.get_ci_build_details",
       "Inspect one Xcode Cloud build run's actions, compiler/build errors & warnings, and test failure details.",
       schema(%{"build_run_id" => id_str()}, ["build_run_id"]), &Handler.get_ci_build_details/2,
       @short_wait, [safety: "read"]},
      {"asc.manage_ci_build",
       "Start a new Xcode Cloud build (action: start with workflow_id and optional git_reference_id / clean) or rerun an existing build (action: rerun with build_run_id and optional clean). Note: Apple's App Store Connect API does not support canceling a running build. Always confirm with the user first.",
       schema(
         %{
           "action" => %{"type" => "string", "enum" => ["start", "rerun"]},
           "workflow_id" => id_str(),
           "git_reference_id" => id_str(),
           "clean" => %{"type" => "boolean"},
           "build_run_id" => id_str(),
           "user_confirmed" => %{"type" => "boolean"}
         },
         ["action"]
       ), &Handler.manage_ci_build/2, @short_wait, [safety: "write"]},
      {"asc.get_app_info",
       "Inspect App Information for an app: primary/secondary categories, age rating declaration, territory availability summary, and price schedule summary.",
       schema(%{"app_id" => id_str()}), &Handler.get_app_info/2, @short_wait, [safety: "read"]},
      {"asc.list_app_clips",
       "List App Clips and their default App Clip experience cards (action and localized subtitles) for an app.",
       schema(%{"app_id" => id_str()}), &Handler.list_app_clips/2, @short_wait, [safety: "read"]},
      {"asc.update_app_clip",
       "Update an App Clip default experience card action (OPEN | VIEW | PLAY) and/or localized subtitle (<= 56 chars). Always confirm with the user first.",
       schema(%{
         "experience_id" => id_str(),
         "localization_id" => id_str(),
         "locale" => str(2, 32),
         "clip_action" => %{"type" => "string", "enum" => ["OPEN", "VIEW", "PLAY"]},
         "subtitle" => str(1, 56)
       }), &Handler.update_app_clip/2, @short_wait, [safety: "write"]}
    ]
  end

  defp id_str, do: str(1, 128)

  defp str(min_len, max_len),
    do: %{"type" => "string", "minLength" => min_len, "maxLength" => max_len}

  defp int_range(min_v, max_v), do: %{"type" => "integer", "minimum" => min_v, "maximum" => max_v}

  defp schema(properties, required \\ []) do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => properties,
      "required" => required
    }
  end
end
