defmodule SalixAgent.AppStoreConnect.Client do
  @moduledoc """
  Thin facade for App Store Connect API v1 and public iTunes Store operations.

  Delegates to cohesive domain submodules under `SalixAgent.AppStoreConnect.*`:
  - `HTTP` — JWT Bearer auth, deadline propagation, 429 backoff, bounded streaming gunzip, same-origin pagination
  - `PublicMarket` — zero-credential iTunes Lookup/Search, 43-country search hints, RSS charts, keyword ranks
  - `Metadata` — version/localization R/W, editable state guards, server-side field limits, 3-step screenshot upload
  - `Reviews` — customer reviews & developer responses
  - `Analytics` — discovery analytics report requests & TSV parsing
  - `TestFlight` — builds, beta groups, beta testers
  - `ReviewSubmissions` — App Review submissions & review details
  - `Sales` — Sales & Trends gzip TSV reports & rollups
  - `XcodeCloud` — workflows, build runs, failure details, rerun
  - `Catalog` — apps, app info, IAP/subscriptions, App Clips
  - `Summary` — bounded concurrent Studio overview probes
  """

  alias SalixAgent.AppStoreConnect.{
    Analytics,
    Catalog,
    Metadata,
    PublicMarket,
    Reviews,
    ReviewSubmissions,
    Sales,
    Summary,
    TestFlight,
    XcodeCloud
  }

  # Metadata & validation
  defdelegate editable_version_states(), to: Metadata
  defdelegate field_limits(), to: Metadata
  defdelegate validate_metadata_fields(params), to: Metadata
  defdelegate get_metadata(credentials, app_id, opts \\ []), to: Metadata
  defdelegate update_draft_metadata(credentials, app_id, params, opts \\ []), to: Metadata
  defdelegate upload_screenshot(credentials, app_id, params, opts \\ []), to: Metadata
  defdelegate list_screenshots(credentials, app_id, opts \\ []), to: Metadata
  defdelegate delete_screenshot(credentials, app_id, screenshot_id, opts \\ []), to: Metadata

  # Public market
  defdelegate public_market(params, opts \\ []), to: PublicMarket
  defdelegate lookup_app_icons(app_ids, opts \\ []), to: PublicMarket

  # Catalog, App Info, IAP, App Clips
  defdelegate list_apps(credentials, opts \\ []), to: Catalog
  defdelegate get_app_info(credentials, app_id, opts \\ []), to: Catalog
  defdelegate list_iap(credentials, app_id, opts \\ []), to: Catalog
  defdelegate list_app_clips(credentials, app_id, opts \\ []), to: Catalog
  defdelegate update_app_clip(credentials, params, opts \\ []), to: Catalog

  # Reviews
  defdelegate list_reviews(credentials, app_id, opts \\ []), to: Reviews
  defdelegate reply_review(credentials, review_id, response_body, opts \\ []), to: Reviews
  defdelegate delete_review_reply(credentials, response_id, opts \\ []), to: Reviews
  defdelegate get_review_response_id(credentials, review_id, opts \\ []), to: Reviews

  # Analytics
  defdelegate get_analytics_summary(credentials, app_id, opts \\ []), to: Analytics
  defdelegate enable_analytics(credentials, app_id, opts \\ []), to: Analytics

  # TestFlight
  defdelegate list_builds(credentials, app_id, opts \\ []), to: TestFlight
  defdelegate list_beta_groups(credentials, app_id, opts \\ []), to: TestFlight
  defdelegate list_beta_testers(credentials, app_id, opts \\ []), to: TestFlight
  defdelegate manage_testflight_build(credentials, params, opts \\ []), to: TestFlight
  defdelegate manage_beta_group(credentials, app_id, params, opts \\ []), to: TestFlight
  defdelegate manage_beta_testers(credentials, app_id, params, opts \\ []), to: TestFlight

  # App Review Submissions
  defdelegate list_review_submissions(credentials, app_id, opts \\ []), to: ReviewSubmissions

  defdelegate manage_review_submission(credentials, app_id, params, opts \\ []),
    to: ReviewSubmissions

  # Sales & Trends
  defdelegate get_sales_report(credentials, params, opts \\ []), to: Sales

  # Xcode Cloud
  defdelegate list_ci_workflows(credentials, app_id, opts \\ []), to: XcodeCloud
  defdelegate get_ci_build_details(credentials, build_run_id, opts \\ []), to: XcodeCloud
  defdelegate manage_ci_build(credentials, params, opts \\ []), to: XcodeCloud

  # Studio Summary
  defdelegate fetch_studio_summary(credentials, app_id, opts \\ []), to: Summary
end
