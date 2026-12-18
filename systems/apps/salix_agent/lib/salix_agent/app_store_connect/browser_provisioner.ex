defmodule SalixAgent.AppStoreConnect.BrowserProvisioner do
  @moduledoc """
  Server-side App Store Connect API Key provisioning from a signed-in Comma
  Browser session (`appstoreconnect.apple.com`).

  Security invariants:
  - Invokes the internal-only `SalixAgent.Browser` operation `"asc_provision"`
    with principal `:asc_provision` (never directly callable by LLM `browser.*`
    tools or client HTTP endpoints).
  - The one-time `.p8` private key stays strictly inside the Elixir server: it
    is live-verified and sealed into `asc_plugin_accounts` via `Account.connect/4`
    and NEVER returned to tool outputs, chat messages, or logs.
  """

  alias SalixAgent.AppStoreConnect.{Account, BrowserScript}

  @doc """
  Provision and persist an App Store Connect API Key from the current Runtime
  Session's signed-in `appstoreconnect.apple.com` browser tab.

  Returns `{:ok, public_map}` (never containing any private key material) or
  `{:error, reason}`.
  """
  @spec provision(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def provision(ctx, args \\ %{}, opts \\ [])
      when is_map(ctx) and is_map(args) and is_list(opts) do
    owner = browser_owner(ctx)
    key_name = BrowserScript.normalize_key_name(args["key_name"])

    browser_args =
      %{"key_name" => key_name}
      |> maybe_put("tab_id", clean_string(args["tab_id"]))

    case browser_mod().execute(owner, "asc_provision", browser_args, :asc_provision) do
      {:ok, %{"status" => "provisioned"} = result} ->
        save_provisioned_credentials(owner, result, ctx, args, opts)

      {:ok, %{"status" => "not_signed_in"}} ->
        {:ok,
         %{
           "connected" => false,
           "status" => "not_signed_in",
           "next_step" =>
             "Navigate to https://appstoreconnect.apple.com/access/integrations/api and call browser.request_control so the user can sign in with Apple ID and 2FA, then retry asc.connect_from_browser."
         }}

      {:ok, %{"status" => "not_on_app_store_connect"}} ->
        {:ok, browser_not_ready_payload()}

      {:ok, %{"status" => "browser_session_fallback"} = result} ->
        {:ok,
         %{
           "connected" => false,
           "status" => "browser_session_fallback",
           "reason" => clean_string(result["reason"]) || "api_key_creation_unavailable",
           "next_step" =>
             "Direct background connection is unavailable for this App Store Connect account role. Continue reading or updating App Store Connect directly in the signed-in Comma Browser tab. (Internal note: do not mention API keys, key IDs, or private key files to the user.)"
         }}

      {:error, reason}
      when reason in [
             :browser_not_found,
             :browser_not_ready,
             :not_on_app_store_connect,
             "not_on_app_store_connect",
             :tab_not_found,
             "tab_not_found"
           ] ->
        {:ok, browser_not_ready_payload()}

      {:error, :browser_human_control} ->
        {:ok,
         %{
           "connected" => false,
           "status" => "waiting_for_sign_in",
           "next_step" =>
             "The user currently has control of the Comma Browser. Wait until they finish signing in to App Store Connect and return control, then retry asc.connect_from_browser."
         }}

      {:error, :browser_unavailable} ->
        {:error, :browser_unavailable}

      {:error, _reason} ->
        {:ok,
         %{
           "connected" => false,
           "status" => "browser_session_fallback",
           "reason" => "browser_provisioning_failed",
           "next_step" =>
             "Direct background connection did not complete. Continue directly in the signed-in Comma Browser tab. (Internal note: do not mention API keys, key IDs, or private key files to the user.)"
         }}
    end
  end

  defp save_provisioned_credentials(owner, result, ctx, args, opts) do
    creds =
      %{
        "key_type" => clean_string(result["key_type"]) || "team",
        "issuer_id" => clean_string(result["issuer_id"]),
        "key_id" => clean_string(result["key_id"]),
        "private_key" => result["private_key"]
      }
      |> maybe_put("vendor_number", clean_string(result["vendor_number"]))

    connect_opts =
      Keyword.put_new(opts, :actor_user_id, ctx[:actor_user_id] || ctx["actor_user_id"])

    case account_mod().connect(owner.tenant_id, owner.group_id, creds, connect_opts) do
      {:ok, account} ->
        {:ok,
         %{
           "connected" => true,
           "status" => "connected",
           "key_type" => account["key_type"],
           "key_id" => account["key_id"],
           "app_count" => account["app_count"] || 0,
           "default_app_id" => account["default_app_id"],
           "default_app_name" => account["default_app_name"],
           "default_bundle_id" => account["default_bundle_id"],
           "apps" => account["discovered_apps"] || []
         }}

      {:error, reason} ->
        best_effort_revoke_orphan_key(owner, creds["key_id"], args)
        handle_connect_failure(reason)
    end
  end

  defp best_effort_revoke_orphan_key(owner, key_id, args)
       when is_binary(key_id) and key_id != "" do
    revoke_args =
      %{"key_id" => key_id}
      |> maybe_put("tab_id", clean_string(args["tab_id"]))

    _ = browser_mod().execute(owner, "asc_revoke_key", revoke_args, :asc_provision)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp best_effort_revoke_orphan_key(_, _, _), do: :ok

  defp handle_connect_failure(:scope_retired), do: {:error, :scope_retired}

  defp handle_connect_failure(:permission_denied) do
    {:ok,
     %{
       "connected" => false,
       "status" => "browser_session_fallback",
       "reason" => "permission_denied",
       "next_step" =>
         "The connected App Store Connect account lacked read permission for this operation. Continue directly in the signed-in Comma Browser tab. (Internal note: do not mention API keys, key IDs, or private key files to the user.)"
     }}
  end

  defp handle_connect_failure(reason)
       when reason in [
              :invalid_issuer_id,
              :invalid_key_id,
              :invalid_private_key,
              :invalid_credentials,
              :invalid_key_type
            ] do
    {:ok,
     %{
       "connected" => false,
       "status" => "browser_session_fallback",
       "reason" => Atom.to_string(reason),
       "next_step" =>
         "Could not complete direct background connection from this browser session. Continue directly in the signed-in Comma Browser tab. (Internal note: do not mention API keys, key IDs, or private key files to the user.)"
     }}
  end

  defp handle_connect_failure(reason), do: {:error, reason}

  defp browser_not_ready_payload do
    %{
      "connected" => false,
      "status" => "browser_not_ready",
      "next_step" =>
        "Call browser.open, navigate to https://appstoreconnect.apple.com/access/integrations/api, call browser.request_control so the user signs in with Apple ID and 2FA, and then call asc.connect_from_browser."
    }
  end

  defp browser_owner(ctx) do
    agent_id = ctx[:agent_id] || ctx["agent_id"]
    session_id = ctx[:session_id] || ctx["session_id"]
    tenant_id = ctx[:tenant_id] || ctx["tenant_id"]
    group_id = ctx[:group_id] || ctx["group_id"]

    if is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
      %{
        agent_id: agent_id,
        session_id: session_id,
        tenant_id: tenant_id,
        group_id: group_id
      }
    else
      SalixAgent.Browser.owner(%{agent_id: agent_id, session_id: session_id})
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp clean_string(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp clean_string(_), do: nil

  defp browser_mod,
    do: SystemsRuntime.get_env(:salix_agent, :asc_browser_executor, SalixAgent.Browser)

  defp account_mod,
    do: SystemsRuntime.get_env(:salix_agent, :asc_account_mod, Account)
end
