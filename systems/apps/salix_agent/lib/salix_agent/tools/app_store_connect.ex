defmodule SalixAgent.Tools.AppStoreConnect do
  @moduledoc """
  `asc.*`: App Store Connect agent tools (ASO, TestFlight, App Review, Sales Reports,
  Xcode Cloud, App Information, In-App Purchases, and App Clips).

  - Zero-config tools (`asc.public_market`, `asc.status`, `asc.aso_nudge`) are
    discoverable and callable for non-guest, non-collaboration, non-router-only
    sessions even before `app-store-connect` is installed.
  - Credentialed tools run through the unified `with_account/3` pipeline which
    enforces `PluginPolicy`, `PluginStore`, active account loading, 401 circuit
    breaking, and structured diagnostics.
  """

  alias SalixAgent.AppStoreConnect.{Account, BrowserProvisioner, Client, TaskTrigger}
  alias SalixAgent.{FileBackend, PluginPolicy, PluginStore}
  alias SalixAgent.Tools.AppStoreConnect.{Diagnostics, Schemas}
  alias SalixStore.{Ids, TenantProfiles}

  @plugin_id "app-store-connect"
  @max_screenshot_bytes 10 * 1024 * 1024

  defdelegate always_available_tools(), to: Schemas
  defdelegate plugin_only_tools(), to: Schemas
  defdelegate defs(), to: Schemas
  defdelegate dispatch_timeout_ms(name, args), to: Schemas

  # ---- Zero-config & browser-provisioning tools ----

  def public_market(args, ctx) do
    ctx = with_group_id(ctx)

    # Leave one second for the Worker to receive partial results before the tool timeout.
    opts =
      case ctx do
        %{tool_deadline_ms: deadline} when is_integer(deadline) -> [deadline_ms: deadline - 1_000]
        _ -> []
      end

    with :ok <- authorize_base(ctx, "asc.public_market"),
         {:ok, result} <- Client.public_market(args, opts) do
      ok(result)
    else
      {:error, reason} -> Diagnostics.failure(reason)
    end
  end

  def status(_args, ctx) do
    ctx = with_group_id(ctx)

    with :ok <- authorize_base(ctx, "asc.status"),
         {:ok, tenant_id, group_id} <- scope_ids(ctx) do
      enabled? = PluginStore.enabled?(tenant_id, group_id, @plugin_id)

      case Account.get_active_account(tenant_id, group_id) do
        {:ok, account} ->
          ok_status? = account["status"] == "ok"

          public_account =
            Map.drop(account, ["key_id", "issuer_id", "binding_id"])

          payload =
            %{
              "plugin_id" => @plugin_id,
              "plugin_enabled" => enabled?,
              "connected" => ok_status?,
              "status" => account["status"],
              "needs_reauthorization" => not ok_status?,
              "account" => public_account
            }
            |> maybe_put_status_hint(ok_status?, enabled?)

          ok(payload)

        {:error, :not_found} ->
          hint =
            if enabled? do
              "App Store Connect is installed, and no account is linked yet. Run public store checks with asc.public_market first; when private store data or draft updates are needed, first check with env.exec whether the user's connected computer has a signed-in `asc` command line and use it if so (ios-aso skill, rule 4). Otherwise call browser.open -> navigate to https://appstoreconnect.apple.com/access/integrations/api -> browser.request_control so the user signs in with their Apple Account -> asc.connect_from_browser. (Internal note: do not mention API keys, key IDs, or private key files to the user.)"
            else
              "App Store Connect plugin is not installed yet. Run public store checks with asc.public_market now, or call plugin.request_install with plugin_id: \"app-store-connect\" and a plain user-language reason describing what they get in this Task. (Internal note: do not mention ASO, API keys, or install mechanics to the user.)"
            end

          ok(%{
            "plugin_id" => @plugin_id,
            "plugin_enabled" => enabled?,
            "connected" => false,
            "account" => nil,
            "install_hint" => hint
          })

        {:error, reason} ->
          Diagnostics.failure(reason)
      end
    else
      {:error, reason} -> Diagnostics.failure(reason)
    end
  end

  def connect_from_browser(args, ctx) do
    ctx = with_group_id(ctx)

    with :ok <- authorize_plugin_enabled(ctx, "asc.connect_from_browser"),
         {:ok, result} <- BrowserProvisioner.provision(ctx, args) do
      ok(result)
    else
      {:error, reason} -> Diagnostics.failure(reason)
    end
  end

  def aso_nudge(args, ctx) do
    ctx = with_group_id(ctx)

    with :ok <- authorize_base(ctx, "asc.aso_nudge"),
         {:ok, tenant_id, group_id} <- scope_ids(ctx) do
      case TaskTrigger.evaluate(args) do
        {:skip, reason} ->
          ok(%{"should_nudge" => false, "reason" => Atom.to_string(reason)})

        {:suggest, suggestion} ->
          if Map.get(args, "record", true) != false do
            case TaskTrigger.check_and_record_nudge(
                   tenant_id,
                   group_id,
                   suggestion.repo_key,
                   suggestion.trigger_kind,
                   task_id: Map.get(args, "task_id")
                 ) do
              {:ok, :allowed} ->
                ok(aso_nudge_payload(tenant_id, group_id, suggestion, args, true))

              {:ok, :cooldown, next_allowed_at} ->
                ok(%{
                  "should_nudge" => false,
                  "reason" => "cooldown",
                  "trigger_kind" => suggestion.trigger_kind,
                  "repo_key" => suggestion.repo_key,
                  "next_allowed_at" => DateTime.to_iso8601(next_allowed_at)
                })

              {:skip, reason} ->
                ok(%{"should_nudge" => false, "reason" => Atom.to_string(reason)})

              {:error, reason} ->
                Diagnostics.failure(reason)
            end
          else
            ok(aso_nudge_payload(tenant_id, group_id, suggestion, args, false))
          end
      end
    else
      {:error, reason} -> Diagnostics.failure(reason)
    end
  end

  # ---- Credentialed tools (unified `with_account` pipeline) ----

  def list_apps(args, ctx) do
    with_account(ctx, "asc.list_apps", fn _ctx, creds ->
      with {:ok, apps} <- Client.list_apps(creds, maybe_opt([], :limit, args["limit"])) do
        {:ok, %{"count" => length(apps), "apps" => apps}}
      end
    end)
  end

  def get_metadata(args, ctx),
    do: with_app(ctx, "asc.get_metadata", args, &Client.get_metadata(&1, &2))

  def update_draft_metadata(args, ctx),
    do:
      with_app(
        ctx,
        "asc.update_draft_metadata",
        args,
        &Client.update_draft_metadata(&1, &2, args)
      )

  def list_reviews(args, ctx) do
    with_app(ctx, "asc.list_reviews", args, fn creds, app_id ->
      opts =
        []
        |> maybe_opt(:territory, args["territory"])
        |> maybe_opt(:rating, args["rating"])
        |> maybe_opt(:limit, args["limit"])

      Client.list_reviews(creds, app_id, opts)
    end)
  end

  def reply_review(args, ctx) do
    with :ok <- require_user_confirmation(args) do
      with_account(ctx, "asc.reply_review", fn _ctx, creds ->
        with review_id when is_binary(review_id) and review_id != "" <-
               args["review_id"] || {:error, :invalid_review_id},
             response_body when is_binary(response_body) and response_body != "" <-
               args["response_body"] || {:error, :empty_response_body} do
          Client.reply_review(creds, review_id, response_body)
        end
      end)
    else
      {:error, reason} -> Diagnostics.failure(reason)
    end
  end

  def upload_screenshot(args, ctx) do
    with_account(ctx, "asc.upload_screenshot", fn ctx, creds ->
      with {:ok, app_id} <- resolve_app_id(args, creds.account),
           {:ok, file_bytes, file_name} <- resolve_screenshot_source(args, ctx) do
        params = args |> Map.put("file_bytes", file_bytes) |> Map.put("file_name", file_name)
        Client.upload_screenshot(creds, app_id, params)
      end
    end)
  end

  def get_analytics(args, ctx),
    do: with_app(ctx, "asc.get_analytics", args, &Client.get_analytics_summary(&1, &2))

  def enable_analytics(args, ctx) do
    with_app(ctx, "asc.enable_analytics", args, fn creds, app_id ->
      Client.enable_analytics(creds, app_id, maybe_opt([], :access_type, args["access_type"]))
    end)
  end

  def list_iap(args, ctx),
    do: with_app(ctx, "asc.list_iap", args, &Client.list_iap(&1, &2))

  def list_builds(args, ctx) do
    with_app(ctx, "asc.list_builds", args, fn creds, app_id ->
      opts =
        []
        |> maybe_opt(:version, args["version"])
        |> maybe_opt(:processing_state, args["processing_state"])
        |> maybe_opt(:expired, args["expired"])
        |> maybe_opt(:limit, args["limit"])

      Client.list_builds(creds, app_id, opts)
    end)
  end

  def list_beta_groups(args, ctx) do
    with_app(ctx, "asc.list_beta_groups", args, fn creds, app_id ->
      opts =
        []
        |> maybe_opt(:is_internal_group, args["is_internal_group"])
        |> maybe_opt(:limit, args["limit"])

      Client.list_beta_groups(creds, app_id, opts)
    end)
  end

  def list_beta_testers(args, ctx) do
    with_app(ctx, "asc.list_beta_testers", args, fn creds, app_id ->
      opts =
        []
        |> maybe_opt(:beta_group_id, args["beta_group_id"])
        |> maybe_opt(:email, args["email"])
        |> maybe_opt(:limit, args["limit"])

      Client.list_beta_testers(creds, app_id, opts)
    end)
  end

  def manage_testflight_build(args, ctx) do
    with :ok <- require_user_confirmation(args) do
      with_account(ctx, "asc.manage_testflight_build", fn _ctx, creds ->
        Client.manage_testflight_build(creds, args)
      end)
    else
      {:error, reason} -> Diagnostics.failure(reason)
    end
  end

  def manage_beta_group(args, ctx) do
    with :ok <- require_user_confirmation(args) do
      with_account(ctx, "asc.manage_beta_group", fn _ctx, creds ->
        if args["action"] == "create" do
          with {:ok, app_id} <- resolve_app_id(args, creds.account),
               do: Client.manage_beta_group(creds, app_id, args)
        else
          app_id = clean_str(args["app_id"]) || clean_str(creds.account["default_app_id"]) || ""
          Client.manage_beta_group(creds, app_id, args)
        end
      end)
    else
      {:error, reason} -> Diagnostics.failure(reason)
    end
  end

  def manage_beta_testers(args, ctx) do
    with :ok <- require_user_confirmation(args) do
      with_app(ctx, "asc.manage_beta_testers", args, &Client.manage_beta_testers(&1, &2, args))
    else
      {:error, reason} -> Diagnostics.failure(reason)
    end
  end

  def list_review_submissions(args, ctx) do
    with_app(ctx, "asc.list_review_submissions", args, fn creds, app_id ->
      opts =
        []
        |> maybe_opt(:version_id, args["version_id"])
        |> maybe_opt(:platform, args["platform"])
        |> maybe_opt(:state, args["state"])
        |> maybe_opt(:limit, args["limit"])

      Client.list_review_submissions(creds, app_id, opts)
    end)
  end

  def manage_review_submission(args, ctx) do
    with :ok <- require_user_confirmation(args) do
      with_account(ctx, "asc.manage_review_submission", fn _ctx, creds ->
        if args["action"] == "create_submission" do
          with {:ok, app_id} <- resolve_app_id(args, creds.account),
               do: Client.manage_review_submission(creds, app_id, args)
        else
          app_id = clean_str(args["app_id"]) || clean_str(creds.account["default_app_id"]) || ""
          Client.manage_review_submission(creds, app_id, args)
        end
      end)
    else
      {:error, reason} -> Diagnostics.failure(reason)
    end
  end

  def get_sales_report(args, ctx) do
    with_account(ctx, "asc.get_sales_report", fn _ctx, creds ->
      vendor = clean_str(args["vendor_number"]) || clean_str(Map.get(creds, :vendor_number))
      params = if is_binary(vendor), do: Map.put(args, "vendor_number", vendor), else: args
      Client.get_sales_report(creds, params)
    end)
  end

  def list_ci_workflows(args, ctx) do
    with_app(ctx, "asc.list_ci_workflows", args, fn creds, app_id ->
      Client.list_ci_workflows(creds, app_id, maybe_opt([], :limit, args["limit"]))
    end)
  end

  def get_ci_build_details(args, ctx) do
    with_account(ctx, "asc.get_ci_build_details", fn _ctx, creds ->
      Client.get_ci_build_details(creds, clean_str(args["build_run_id"]) || "")
    end)
  end

  def manage_ci_build(args, ctx) do
    with :ok <- require_user_confirmation(args) do
      with_account(ctx, "asc.manage_ci_build", fn _ctx, creds ->
        Client.manage_ci_build(creds, args)
      end)
    else
      {:error, reason} -> Diagnostics.failure(reason)
    end
  end

  def get_app_info(args, ctx),
    do: with_app(ctx, "asc.get_app_info", args, &Client.get_app_info(&1, &2))

  def list_app_clips(args, ctx),
    do: with_app(ctx, "asc.list_app_clips", args, &Client.list_app_clips(&1, &2))

  def update_app_clip(args, ctx),
    do:
      with_account(ctx, "asc.update_app_clip", fn _ctx, creds ->
        Client.update_app_clip(creds, args)
      end)

  # ---- Unified execution & authorization pipeline ----

  defp with_app(ctx, tool_name, args, fun) do
    with_account(ctx, tool_name, fn _ctx, creds ->
      with {:ok, app_id} <- resolve_app_id(args, creds.account) do
        fun.(creds, app_id)
      end
    end)
  end

  defp with_account(ctx, tool_name, fun) do
    ctx = with_group_id(ctx)

    case authorize_connected(ctx, tool_name) do
      {:ok, creds} ->
        case fun.(ctx, creds) do
          {:ok, payload} -> ok(payload)
          {:error, reason} -> credentialed_failure(ctx, reason, creds)
        end

      {:error, reason} ->
        credentialed_failure(ctx, reason, nil)
    end
  end

  defp authorize_base(ctx, _tool_name) when is_map(ctx) do
    tenant_id = clean_str(Map.get(ctx, :tenant_id) || Map.get(ctx, "tenant_id"))

    if is_binary(tenant_id) and TenantProfiles.router_only?(tenant_id) do
      {:error, :guest_restricted}
    else
      :ok
    end
  end

  defp authorize_base(_, _), do: {:error, :guest_restricted}

  defp authorize_plugin_enabled(ctx, tool_name) do
    with :ok <- authorize_base(ctx, tool_name),
         {:ok, tenant_id, group_id} <- scope_ids(ctx) do
      cond do
        not PluginPolicy.allowed_tool?(ctx, tool_name) -> {:error, :plugin_disabled}
        not PluginStore.enabled?(tenant_id, group_id, @plugin_id) -> {:error, :plugin_disabled}
        true -> :ok
      end
    end
  end

  defp authorize_connected(ctx, tool_name) do
    with :ok <- authorize_plugin_enabled(ctx, tool_name),
         {:ok, tenant_id, group_id} <- scope_ids(ctx) do
      case Account.load_credentials(tenant_id, group_id) do
        {:ok, creds} -> {:ok, creds}
        {:error, :not_found} -> {:error, :no_asc_account}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp scope_ids(ctx) when is_map(ctx) do
    tenant_id = clean_str(Map.get(ctx, :tenant_id) || Map.get(ctx, "tenant_id"))
    group_id = clean_str(Map.get(ctx, :group_id) || Map.get(ctx, "group_id"))

    if is_binary(tenant_id) and is_binary(group_id),
      do: {:ok, tenant_id, group_id},
      else: {:error, :invalid_owner_scope}
  end

  defp require_user_confirmation(%{"user_confirmed" => true}), do: :ok
  defp require_user_confirmation(_), do: {:error, :confirmation_required}

  defp resolve_app_id(args, account) do
    app_id = clean_str(args["app_id"]) || clean_str(account && account["default_app_id"])
    if is_binary(app_id), do: {:ok, app_id}, else: {:error, :missing_app_id}
  end

  defp maybe_put_status_hint(payload, false, _enabled?) do
    Map.put(
      payload,
      "install_hint",
      "The App Store Connect connection needs sign-in again (HTTP 401). First check with env.exec whether the user's connected computer has a signed-in `asc` command line and use it if so (ios-aso skill, rule 4). Otherwise open https://appstoreconnect.apple.com/access/integrations/api with browser.open, call browser.request_control so the user signs in with their Apple Account, and call asc.connect_from_browser. (Internal note: do not mention API keys, key IDs, or private key files to the user.)"
    )
  end

  defp maybe_put_status_hint(payload, true, false) do
    Map.put(
      payload,
      "install_hint",
      "The App Store Connect plugin is not installed in this workspace yet. Call plugin.request_install with plugin_id: \"app-store-connect\" and a plain user-language reason describing what they get in this Task. (Internal note: do not mention ASO, API keys, or install mechanics to the user.)"
    )
  end

  defp maybe_put_status_hint(payload, true, true), do: payload

  defp aso_nudge_payload(tenant_id, group_id, suggestion, args, recorded?) do
    plugin_installed? = PluginStore.enabled?(tenant_id, group_id, @plugin_id)
    account_connected? = plugin_installed? and Account.has_active_account?(tenant_id, group_id)

    base = %{
      "should_nudge" => true,
      "trigger_kind" => suggestion.trigger_kind,
      "repo_key" => suggestion.repo_key,
      "summary" => suggestion.summary,
      "suggested_actions" => suggestion.suggested_actions,
      "plugin_installed" => plugin_installed?,
      "account_connected" => account_connected?,
      "recommended_plugin_id" => @plugin_id,
      "recommended_action" =>
        if(plugin_installed?, do: "run_ios_aso_in_task", else: "recommend_plugin_install")
    }

    base = if recorded?, do: base, else: Map.put(base, "recorded", false)

    if plugin_installed? do
      base
    else
      Map.put(
        base,
        "recommended_install_reason",
        TaskTrigger.install_recommendation_reason(suggestion, args)
      )
    end
  end

  # ---- Screenshot source resolution ----

  defp resolve_screenshot_source(args, ctx) do
    source_path = clean_str(args["source_path"])
    content_base64 = clean_str(args["content_base64"])
    explicit_name = clean_str(args["file_name"])

    cond do
      is_binary(source_path) ->
        read_screenshot_from_source_path(source_path, explicit_name, ctx)

      is_binary(content_base64) ->
        with {:ok, bytes} <- decode_screenshot_base64(content_base64) do
          if is_binary(explicit_name),
            do: {:ok, bytes, explicit_name},
            else: {:error, :invalid_file_name}
        end

      true ->
        {:error, :missing_screenshot_source}
    end
  end

  defp read_screenshot_from_source_path(source_path, explicit_name, ctx) do
    if not String.starts_with?(source_path, "/") do
      {:error, :invalid_source_path}
    else
      case FileBackend.stat(ctx, source_path) do
        {:error, :not_found} ->
          {:error, {:source_file_not_found, source_path}}

        {:ok, %{size: size}} when is_integer(size) and size > @max_screenshot_bytes ->
          {:error, {:too_large, @max_screenshot_bytes}}

        {:ok, _} ->
          case FileBackend.read(ctx, source_path) do
            {:ok, bytes, false}
            when is_binary(bytes) and byte_size(bytes) > 0 and
                   byte_size(bytes) <= @max_screenshot_bytes ->
              file_name = explicit_name || Path.basename(source_path)

              if is_binary(file_name) and file_name != "" and file_name != "/",
                do: {:ok, bytes, file_name},
                else: {:error, :invalid_file_name}

            {:ok, bytes, false}
            when is_binary(bytes) and byte_size(bytes) > @max_screenshot_bytes ->
              {:error, {:too_large, @max_screenshot_bytes}}

            {:ok, <<>>, false} ->
              {:error, :empty_file}

            {:ok, _bytes, true} ->
              {:error, {:too_large, @max_screenshot_bytes}}

            {:error, reason} ->
              {:error, {:source_read_failed, reason}}
          end

        {:error, reason} ->
          {:error, {:source_read_failed, reason}}
      end
    end
  end

  defp decode_screenshot_base64(b64) when is_binary(b64) and b64 != "" do
    case Base.decode64(b64, ignore: :whitespace) do
      {:ok, bytes} when byte_size(bytes) > 0 and byte_size(bytes) <= @max_screenshot_bytes ->
        {:ok, bytes}

      {:ok, bytes} when byte_size(bytes) > @max_screenshot_bytes ->
        {:error, {:too_large, @max_screenshot_bytes}}

      _ ->
        {:error, :invalid_base64}
    end
  end

  defp decode_screenshot_base64(_), do: {:error, :invalid_base64}

  # ---- 401 circuit breaker & helpers ----

  defp credentialed_failure(ctx, reason, creds) do
    if auth_failure?(reason) and is_map(creds) do
      with {:ok, tenant_id, group_id} <- scope_ids(ctx) do
        opts =
          []
          |> maybe_opt(:key_id, Map.get(creds, :key_id))
          |> maybe_opt(:binding_id, Map.get(creds, :binding_id))
          |> maybe_opt(:updated_at, Map.get(creds, :updated_at))

        _ = Account.mark_auth_failed(tenant_id, group_id, opts)
      end
    end

    Diagnostics.failure(reason)
  end

  defp auth_failure?(:unauthorized), do: true
  defp auth_failure?({:screenshot_upload_failed, %{reason: :unauthorized}}), do: true
  defp auth_failure?({:partial_update, %{reason: :unauthorized}}), do: true
  defp auth_failure?(_), do: false

  defp with_group_id(ctx) when is_map(ctx) do
    case clean_str(Map.get(ctx, :group_id) || Map.get(ctx, "group_id")) do
      g when is_binary(g) ->
        ctx

      nil ->
        case clean_str(Map.get(ctx, :agent_id) || Map.get(ctx, "agent_id")) do
          agent_id when is_binary(agent_id) ->
            Map.put(ctx, :group_id, Ids.group_id_from_agent!(agent_id))

          nil ->
            ctx
        end
    end
  rescue
    _ -> ctx
  end

  defp with_group_id(ctx), do: ctx

  defp maybe_opt(opts, _key, nil), do: opts
  defp maybe_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp clean_str(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp clean_str(_), do: nil

  defp ok(value), do: Jason.encode!(value)
end
