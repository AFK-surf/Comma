defmodule SalixAgent.Tools.AppStoreConnect.Diagnostics do
  @moduledoc """
  Structured tool-failure diagnostics for `asc.*` tools.
  """

  def failure(reason) do
    {code, message, details} = diagnostic(reason)
    payload = Map.merge(%{"code" => code, "message" => message}, details)

    {:tool_failure, Jason.encode!(%{"ok" => false, "error" => payload}), code, "user_reportable",
     message, []}
  end

  def diagnostic(:confirmation_required),
    do:
      {"confirmation_required",
       "This App Store Connect action is externally visible or irreversible. Confirm the exact action and target with the user first, then re-invoke with user_confirmed: true.",
       %{}}

  def diagnostic(:guest_restricted),
    do:
      {"guest_restricted",
       "App Store Connect tools are not available in guest, collaborative, or router-only workspaces.",
       %{}}

  def diagnostic(:plugin_disabled),
    do:
      {"plugin_disabled",
       "The App Store Connect plugin is not enabled in this workspace. Call plugin.request_install with plugin_id: \"app-store-connect\" or ask the user to enable it in Plugins.",
       %{}}

  def diagnostic(:no_asc_account),
    do:
      {"no_asc_account",
       "App Store Connect is not connected in this workspace yet. First check with env.exec whether the user's connected computer has a signed-in `asc` command line and use it if so (ios-aso skill, rule 4). Otherwise call browser.open, navigate to https://appstoreconnect.apple.com/access/integrations/api, call browser.request_control so the user signs in with their Apple Account, then call asc.connect_from_browser. (Internal note: do not mention API keys, key IDs, or private key files to the user.)",
       %{}}

  def diagnostic(:reauthorization_required),
    do:
      {"asc_reauthorization_required",
       "The App Store Connect connection expired or was revoked (HTTP 401). First check with env.exec whether the user's connected computer has a signed-in `asc` command line and use it if so (ios-aso skill, rule 4). Otherwise sign in again via browser.open -> browser.request_control -> asc.connect_from_browser.",
       %{}}

  def diagnostic(:browser_unavailable),
    do:
      {"browser_unavailable",
       "Comma Browser is currently unavailable for this workspace. Retry shortly or check workspace browser settings.",
       %{}}

  def diagnostic(:scope_retired),
    do:
      {"scope_retired", "This workspace group has been retired and cannot connect new accounts.",
       %{}}

  def diagnostic(:invalid_owner_scope),
    do:
      {"invalid_owner_scope", "App Store Connect tools require a valid tenant and group context.",
       %{}}

  def diagnostic(:missing_app_id),
    do:
      {"missing_app_id",
       "No app_id was provided and the connected account has no default_app_id. Call asc.list_apps first and pass app_id.",
       %{}}

  def diagnostic(:version_not_editable),
    do:
      {"version_not_editable",
       "Refused write: target App Store version is not in an editable state (must be PREPARE_FOR_SUBMISSION or DEVELOPER_REJECTED).",
       %{}}

  def diagnostic(:version_app_mismatch),
    do:
      {"version_app_mismatch",
       "Refused write: target App Store version does not belong to the specified app_id.", %{}}

  def diagnostic(:unsupported_platform),
    do:
      {"unsupported_platform",
       "Refused write: target App Store version is not an iOS (IOS) version.", %{}}

  def diagnostic(:app_info_not_editable),
    do:
      {"app_info_not_editable",
       "Refused write: no editable App Info (PREPARE_FOR_SUBMISSION or DEVELOPER_REJECTED) was found for this app.",
       %{}}

  def diagnostic(:localization_not_editable),
    do:
      {"localization_not_editable",
       "Refused write: localization ID does not belong to the verified editable version or App Info.",
       %{}}

  def diagnostic(:localization_locale_mismatch),
    do:
      {"localization_locale_mismatch",
       "Refused write: explicit localization ID belongs to a different locale than requested.",
       %{}}

  def diagnostic({:chunk_upload_failed, inner}) when inner in [:unauthorized, :forbidden],
    do:
      {"chunk_upload_failed",
       "Apple's pre-signed asset upload URL rejected the chunk transfer (expired or unauthorized upload URL). Retry the screenshot upload — reconnecting App Store Connect is not needed.",
       %{"cause" => Atom.to_string(inner)}}

  def diagnostic({:chunk_upload_failed, {:http_error, status, _detail}}),
    do:
      {"chunk_upload_failed",
       "Apple's asset upload storage returned HTTP #{status} during chunk transfer. Retry the screenshot upload.",
       %{"cause" => "http_#{status}"}}

  def diagnostic({:chunk_upload_failed, inner}),
    do:
      {"chunk_upload_failed",
       "Screenshot chunk transfer to Apple asset storage failed (#{inspect(inner)}). Retry the screenshot upload.",
       %{"cause" => "storage_transfer_failed"}}

  def diagnostic(:invalid_upload_url),
    do:
      {"invalid_upload_url", "Refused upload: Apple returned an invalid or non-HTTPS upload URL.",
       %{}}

  def diagnostic(:response_too_large),
    do:
      {"response_too_large", "App Store Connect response exceeded the maximum allowed size.", %{}}

  def diagnostic(:invalid_pagination_url),
    do: {"invalid_pagination_url", "App Store Connect returned an untrusted pagination URL.", %{}}

  def diagnostic({:partial_update, %{updated: updated, failed: failed, reason: reason}}) do
    {inner_code, inner_msg, _} = diagnostic(reason)

    {"partial_update",
     "Partially updated metadata (succeeded: #{Enum.join(updated, ", ")}; failed: #{Enum.join(failed, ", ")}): #{inner_msg}",
     %{"updated_fields" => updated, "failed_fields" => failed, "cause" => inner_code}}
  end

  def diagnostic({:screenshot_upload_failed, %{screenshot_id: id, reason: reason}}) do
    {inner_code, inner_msg, _} = diagnostic(reason)

    {"screenshot_upload_failed", "Screenshot upload failed after reserving #{id}: #{inner_msg}",
     %{"screenshot_id" => id, "cause" => inner_code}}
  end

  def diagnostic(:unsupported_country),
    do:
      {"unsupported_country", "Unsupported App Store country code for suggest storefront lookup.",
       %{}}

  def diagnostic(:missing_screenshot_source),
    do:
      {"invalid_argument",
       "asc.upload_screenshot requires source_path (absolute workspace or /drive path) or content_base64.",
       %{}}

  def diagnostic(:invalid_source_path),
    do:
      {"invalid_argument",
       "source_path must be an absolute workspace or /drive path starting with '/'.", %{}}

  def diagnostic({:source_file_not_found, path}),
    do: {"not_found", "Screenshot source_path was not found: #{path}.", %{"source_path" => path}}

  def diagnostic({:source_read_failed, _reason}),
    do: {"source_read_failed", "Failed to read screenshot file from source_path.", %{}}

  def diagnostic(:invalid_file_name),
    do: {"invalid_argument", "A non-empty file_name is required for asc.upload_screenshot.", %{}}

  def diagnostic(:empty_file), do: {"invalid_argument", "Screenshot file is empty.", %{}}

  def diagnostic(:file_too_large),
    do:
      {"too_large", "Screenshot exceeds the 10 MiB size limit.",
       %{"max_bytes" => 10 * 1024 * 1024}}

  def diagnostic({:field_too_long, "keywords", max_len, actual}),
    do:
      {"field_too_long",
       "Field keywords exceeds App Store limit of #{max_len} UTF-8 bytes (got #{actual}).",
       %{"field" => "keywords", "max_length" => max_len, "actual_length" => actual}}

  def diagnostic({:field_too_long, field, max_len, actual}),
    do:
      {"field_too_long",
       "Field #{field} exceeds App Store limit of #{max_len} characters (got #{actual}).",
       %{"field" => field, "max_length" => max_len, "actual_length" => actual}}

  def diagnostic(:unauthorized),
    do:
      {"invalid_credentials",
       "App Store Connect rejected the stored credentials (HTTP 401). Reconnect in-task via browser.open -> browser.request_control -> asc.connect_from_browser.",
       %{}}

  def diagnostic(:forbidden),
    do:
      {"permission_denied",
       "The connected App Store Connect account lacks permission for this operation (HTTP 403).",
       %{}}

  def diagnostic(:not_found),
    do: {"not_found", "The requested App Store Connect resource was not found.", %{}}

  def diagnostic(:rate_limited),
    do: {"rate_limited", "App Store Connect rate limit reached (HTTP 429). Retry shortly.", %{}}

  def diagnostic({:conflict, detail}),
    do:
      {"conflict", detail || "App Store Connect rejected the request with a conflict (HTTP 409).",
       %{}}

  def diagnostic({:http_error, status, detail}),
    do:
      {"asc_http_error", detail || "App Store Connect returned HTTP #{status}.",
       %{"status" => status}}

  def diagnostic({:localization_not_found, locale}),
    do:
      {"localization_not_found", "No App Store localization found for locale #{locale}.",
       %{"locale" => locale}}

  def diagnostic(:missing_lookup_identifier),
    do: {"invalid_argument", "asc.public_market lookup requires bundle_id or app_id.", %{}}

  def diagnostic(:missing_search_term),
    do: {"invalid_argument", "asc.public_market search/suggest requires a non-empty term.", %{}}

  def diagnostic(:invalid_action),
    do: {"invalid_argument", "Invalid action for this App Store Connect tool.", %{}}

  def diagnostic(:invalid_build_id),
    do: {"invalid_argument", "A valid TestFlight build_id is required.", %{}}

  def diagnostic(:invalid_uses_non_exempt_encryption),
    do: {"invalid_argument", "uses_non_exempt_encryption must be a boolean (true or false).", %{}}

  def diagnostic(:invalid_beta_group_id),
    do: {"invalid_argument", "A valid TestFlight beta_group_id is required.", %{}}

  def diagnostic(:missing_beta_group_ids),
    do: {"invalid_argument", "Provide at least one TestFlight beta_group_id.", %{}}

  def diagnostic(:invalid_group_name),
    do:
      {"invalid_argument",
       "A non-empty TestFlight beta group name (<= 255 characters) is required.", %{}}

  def diagnostic(:invalid_tester_id),
    do: {"invalid_argument", "Provide a valid tester_id or email for the TestFlight tester.", %{}}

  def diagnostic(:invalid_email),
    do: {"invalid_argument", "Provide a valid email address for the TestFlight tester.", %{}}

  def diagnostic(:invalid_locale),
    do: {"invalid_argument", "Provide a valid locale code (for example en-US or zh-Hans).", %{}}

  def diagnostic(:tester_not_found),
    do: {"not_found", "No matching TestFlight beta tester was found for that email.", %{}}

  def diagnostic(:missing_keywords),
    do: {"invalid_argument", "Provide 1 to 20 non-empty keywords to check rankings.", %{}}

  def diagnostic(:invalid_genre_id),
    do: {"invalid_argument", "Provide a valid App Store category genre_id.", %{}}

  def diagnostic(:invalid_submission_id),
    do: {"invalid_argument", "A valid App Review submission_id is required.", %{}}

  def diagnostic(:invalid_review_detail_id),
    do: {"invalid_argument", "A valid review_detail_id is required.", %{}}

  def diagnostic(:invalid_item_type),
    do: {"invalid_argument", "Unsupported App Review submission item_type.", %{}}

  def diagnostic(:invalid_item_id),
    do: {"invalid_argument", "A valid App Review item_id is required.", %{}}

  def diagnostic(:invalid_vendor_number),
    do:
      {"sales_vendor_unavailable",
       "No saved App Store Connect sales vendor number is available for this connection yet. Reconnect via Comma Browser sign-in (asc.connect_from_browser) or inspect Sales and Trends directly in the signed-in browser tab. (Internal note: never ask the user for a vendor number.)",
       %{}}

  def diagnostic(:invalid_report_type),
    do: {"invalid_argument", "Unsupported Sales Report report_type.", %{}}

  def diagnostic(:invalid_report_sub_type),
    do: {"invalid_argument", "Unsupported Sales Report report_sub_type.", %{}}

  def diagnostic(:invalid_frequency),
    do: {"invalid_argument", "Unsupported Sales Report frequency.", %{}}

  def diagnostic(:invalid_report_date),
    do:
      {"invalid_argument",
       "Provide either days (1..30) or a valid report_date (YYYY-MM-DD, YYYY-MM, or YYYY).", %{}}

  def diagnostic(:invalid_workflow_id),
    do: {"invalid_argument", "A valid Xcode Cloud workflow_id is required.", %{}}

  def diagnostic(:invalid_git_reference_id),
    do: {"invalid_argument", "Provide a valid Xcode Cloud git_reference_id.", %{}}

  def diagnostic(:invalid_build_run_id),
    do: {"invalid_argument", "A valid Xcode Cloud build_run_id is required.", %{}}

  def diagnostic(:cancel_not_supported_by_apple),
    do:
      {"unsupported_operation",
       "Apple's App Store Connect API does not support canceling a running Xcode Cloud build. Cancel it in Xcode or App Store Connect web.",
       %{}}

  def diagnostic(:invalid_experience_id),
    do: {"invalid_argument", "A valid App Clip experience_id is required.", %{}}

  def diagnostic(:invalid_app_clip_action),
    do: {"invalid_argument", "App Clip clip_action must be OPEN, VIEW, or PLAY.", %{}}

  def diagnostic(:no_fields_to_update),
    do: {"invalid_argument", "Provide at least one metadata field to update.", %{}}

  def diagnostic(:invalid_base64),
    do:
      {"invalid_argument", "content_base64 must be a valid non-empty base64-encoded image.", %{}}

  def diagnostic({:too_large, max_bytes}),
    do:
      {"too_large", "Screenshot exceeds the #{max_bytes}-byte size limit.",
       %{"max_bytes" => max_bytes}}

  def diagnostic(_reason), do: {"asc_error", "App Store Connect operation failed.", %{}}
end
