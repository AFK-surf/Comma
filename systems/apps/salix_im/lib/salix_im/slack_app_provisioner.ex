defmodule SalixIM.SlackAppProvisioner do
  @moduledoc """
  One-shot Slack App creation from an App Configuration Token (`xoxe.xoxp-...`
  access token or `xoxe-...` refresh token) via `apps.manifest.create`.

  The configuration token is used once to mint the app and is never persisted,
  logged, or returned. Local connect preconditions are validated before any
  outbound Slack request so invalid inputs never create orphan Slack apps.
  """

  alias SalixIM.{ProviderConnects, ProviderHTTP}
  alias SalixIM.Provider.Slack.API

  @max_token_bytes 4096
  @slack_timeout_ms 10_000
  @config_token_regex ~r/\Axoxe(?:\.xoxp)?-[^\s\x00-\x1f\x7f]+\z/
  @access_token_regex ~r/\Axoxe\.xoxp-[^\s\x00-\x1f\x7f]+\z/

  @doc """
  Create a Slack App via `apps.manifest.create` and bind it as a Slack IM
  connect for `group_id`.
  """
  @spec create_connect_from_config_token(String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def create_connect_from_config_token(tenant_id, group_id, attrs) when is_map(attrs) do
    safe_attrs = Map.drop(attrs, ["config_token"])

    with {:ok, config_token} <- validate_config_token(attrs["config_token"]),
         :ok <-
           ProviderConnects.validate_slack_im_connect_preconditions(
             tenant_id,
             group_id,
             safe_attrs
           ),
         {:ok, access_token} <- resolve_access_token(config_token),
         app_name = nonblank(safe_attrs["app_name"], "Comma"),
         %{manifest: manifest} = ProviderHTTP.slack_manifest(app_name),
         {:ok, created} <- create_slack_app(access_token, manifest) do
      bind_created_app(tenant_id, group_id, safe_attrs, app_name, created)
    end
  end

  def create_connect_from_config_token(_tenant_id, _group_id, _attrs),
    do: {:error, :invalid_configuration_token}

  defp bind_created_app(tenant_id, group_id, safe_attrs, app_name, created) do
    case extract_credentials(created) do
      {:ok, credentials} ->
        connect_attrs =
          safe_attrs
          |> Map.merge(credentials)
          |> Map.put("app_name", app_name)

        case ProviderConnects.create_slack_im_connect(tenant_id, group_id, connect_attrs) do
          {:ok, connect} ->
            {:ok, connect}

          {:error, _reason} ->
            {:error, {:slack_app_created_connect_failed, credentials["app_id"]}}
        end

      {:error, {:incomplete_credentials, app_id}} ->
        {:error, {:slack_app_created_connect_failed, app_id}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp validate_config_token(token)
       when is_binary(token) and byte_size(token) <= @max_token_bytes do
    trimmed = String.trim(token)

    if Regex.match?(@config_token_regex, trimmed) do
      {:ok, trimmed}
    else
      {:error, :invalid_configuration_token}
    end
  end

  defp validate_config_token(_token), do: {:error, :invalid_configuration_token}

  defp validate_rotated_access_token(token)
       when is_binary(token) and byte_size(token) <= @max_token_bytes do
    if Regex.match?(@access_token_regex, token) do
      {:ok, token}
    else
      {:error, :invalid_configuration_token}
    end
  end

  defp validate_rotated_access_token(_token), do: {:error, :invalid_configuration_token}

  defp resolve_access_token("xoxe.xoxp-" <> _ = access_token), do: {:ok, access_token}

  defp resolve_access_token("xoxe-" <> _ = refresh_token) do
    case call_slack(nil, "tooling.tokens.rotate", [refresh_token: refresh_token], :rotate) do
      {:ok, %{"token" => token}} ->
        validate_rotated_access_token(token)

      {:ok, _other} ->
        {:error, :invalid_configuration_token}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp create_slack_app(access_token, manifest) do
    call_slack(access_token, "apps.manifest.create", [manifest: Jason.encode!(manifest)], :create)
  end

  defp extract_credentials(%{"app_id" => app_id, "credentials" => creds})
       when is_binary(app_id) and is_map(creds) do
    trimmed_app_id = trim(app_id)

    extracted = %{
      "app_id" => trimmed_app_id,
      "client_id" => trim(creds["client_id"]),
      "client_secret" => trim(creds["client_secret"]),
      "signing_secret" => trim(creds["signing_secret"])
    }

    cond do
      trimmed_app_id == "" ->
        {:error, :slack_create_timeout}

      Enum.all?(Map.values(extracted), &(&1 != "")) ->
        {:ok, extracted}

      true ->
        {:error, {:incomplete_credentials, trimmed_app_id}}
    end
  end

  defp extract_credentials(%{"app_id" => app_id}) when is_binary(app_id) do
    case trim(app_id) do
      "" -> {:error, :slack_create_timeout}
      trimmed -> {:error, {:incomplete_credentials, trimmed}}
    end
  end

  defp extract_credentials(_other), do: {:error, :slack_create_timeout}

  defp call_slack(token, method, fields, phase) do
    {:ok,
     API.request_form(token, method, fields,
       timeout_ms: @slack_timeout_ms,
       pool_retries: 0
     )}
  rescue
    error in API.Error ->
      {:error, classify_error(error, phase)}

    error ->
      {:error, classify_transport_error(error, phase)}
  end

  defp classify_error(%API.Error{} = error, phase) do
    cond do
      is_integer(error.retry_after) and error.retry_after > 0 ->
        {:rate_limited, error.retry_after}

      error.message == "ratelimited" ->
        {:rate_limited, 60}

      error.message in ~w(invalid_auth token_expired token_revoked invalid_refresh_token not_authed) ->
        :invalid_configuration_token

      error.message in ~w(no_permission access_denied app_not_found app_not_eligible missing_scope not_allowed_token_type restricted_action enterprise_is_restricted team_access_not_granted not_in_team) ->
        :configuration_access_denied

      error.message == "invalid_manifest" ->
        :invalid_manifest

      phase == :create and (error.status == 504 or timeout_error_message?(error.message)) ->
        :slack_create_timeout

      true ->
        :slack_unavailable
    end
  end

  defp classify_transport_error(%{reason: :timeout}, :create), do: :slack_create_timeout
  defp classify_transport_error(_error, _phase), do: :slack_unavailable

  defp timeout_error_message?(message) when is_binary(message) do
    down = String.downcase(message)
    String.contains?(down, "timeout") or String.contains?(down, "timed out")
  end

  defp timeout_error_message?(_message), do: false

  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(_value), do: ""

  defp nonblank(value, default) do
    case trim(value) do
      "" -> default
      trimmed -> trimmed
    end
  end
end
