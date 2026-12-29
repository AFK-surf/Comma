defmodule SalixIM.SlackChecks do
  @moduledoc """
  On-demand live bot health checks for one Slack connect, consumed by
  `BridgeForTeams.RunChecks.run_slack_bot/3` over Salix `:erpc`.

  Verifies the Bot token live via Slack `auth.test` and counts joined channels
  with up to 2 bounded `users.conversations` pages (200 channels per page,
  non-archived). Never returns raw secrets or tokens.
  """

  alias SalixIM.Provider.Slack.API, as: SlackAPI
  alias SalixIM.ProviderConnects

  @joined_channels_page_limit 200
  @joined_channels_max_pages 2

  @definite_auth_errors ~w(
    invalid_auth
    token_revoked
    token_expired
    account_inactive
    not_authed
    invalid_token
  )

  @transient_slack_errors ~w(
    rate_limited
    internal_error
    fatal_error
    timeout
    request_timeout
    service_unavailable
    temporarily_unavailable
  )

  @doc """
  Runs live Slack bot health checks for a single group-scoped Slack connect.

  Expects `params` with `"tenant_id"`, `"group_id"`, and `"connect_id"` (string
  or atom keys). Returns `{:ok, evidence}` or `{:error, reason}`.
  """
  @spec bot_health(map()) :: {:ok, map()} | {:error, term()}
  def bot_health(params) when is_map(params) do
    tenant_id = trim(get(params, "tenant_id"))
    group_id = trim(get(params, "group_id"))
    connect_id = trim(get(params, "connect_id"))

    with true <-
           (tenant_id != "" and group_id != "" and connect_id != "") ||
             {:error, :invalid_request},
         {:ok, connect} <- resolve_connect(tenant_id, group_id, connect_id),
         {:ok, bot_token} <- require_bot_token(connect),
         {:ok, identity} <- check_auth_test(bot_token) do
      {channels_joined, channels_truncated, channels_error} = count_joined_channels(connect)

      {:ok,
       %{
         "ok" => true,
         "redacted" => true,
         "token_live" => true,
         "connect_id" => connect_id,
         "app_id" => trim(connect["app_id"]),
         "bot_id" => identity.bot_id,
         "bot_user_id_fingerprint" => fingerprint(identity.bot_user_id),
         "workspace_id" => identity.workspace_id,
         "channels_joined" => channels_joined,
         "channels_truncated" => channels_truncated,
         "channels_error" => channels_error,
         "checked_at" => checked_at()
       }}
    end
  end

  def bot_health(_params), do: {:error, :invalid_request}

  defp resolve_connect(tenant_id, group_id, connect_id) do
    case ProviderConnects.get_active_connect_by_id(group_id, connect_id, "slack") do
      {:ok, %{"tenant_id" => ^tenant_id} = connect} ->
        if connect["disabled_at"] in [nil, ""] do
          {:ok, connect}
        else
          {:error, :connect_inactive}
        end

      {:ok, _other_tenant} ->
        {:error, :connect_not_found}

      {:error, :not_found} ->
        {:error, :connect_not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp require_bot_token(connect) do
    case trim(connect["bot_token"]) do
      "" -> {:error, :token_missing}
      token -> {:ok, token}
    end
  end

  defp check_auth_test(bot_token) do
    identity = SlackAPI.auth_test(bot_token)
    bot_id = trim(identity["bot_id"])
    bot_user_id = trim(identity["user_id"])
    workspace_id = trim(identity["team_id"])

    if bot_id != "" and bot_user_id != "" and workspace_id != "" do
      {:ok, %{bot_id: bot_id, bot_user_id: bot_user_id, workspace_id: workspace_id}}
    else
      {:error, :token_invalid}
    end
  rescue
    e in SlackAPI.Error ->
      {:error, classify_auth_error(e)}
  end

  defp classify_auth_error(%SlackAPI.Error{status: status})
       when status in [408, 429] or (is_integer(status) and status >= 500),
       do: :unavailable

  defp classify_auth_error(%SlackAPI.Error{retry_after: retry_after})
       when is_integer(retry_after) and retry_after > 0,
       do: :unavailable

  defp classify_auth_error(%SlackAPI.Error{message: msg}) when is_binary(msg) do
    down = String.downcase(msg)

    cond do
      msg in @definite_auth_errors ->
        :token_invalid

      msg in @transient_slack_errors ->
        :unavailable

      String.starts_with?(down, "slack api request failed:") or
        String.contains?(down, "timeout") or
        String.contains?(down, "econnrefused") or
          String.contains?(down, "closed") ->
        :unavailable

      true ->
        {:slack_api_error, msg}
    end
  end

  defp classify_auth_error(_error), do: :unavailable

  defp count_joined_channels(connect) do
    inst = SlackAPI.installation(connect)
    walk_joined_channels(inst, nil, @joined_channels_max_pages, 0)
  rescue
    e in SlackAPI.Error ->
      {nil, false, SlackAPI.error_message(e)}

    ArgumentError ->
      {nil, false, "Slack installation credentials incomplete"}
  end

  defp walk_joined_channels(_inst, _cursor, 0, total), do: {total, true, nil}

  defp walk_joined_channels(inst, cursor, pages_left, total) do
    opts =
      [
        limit: @joined_channels_page_limit,
        types: ["public_channel", "private_channel"],
        exclude_archived: true
      ]
      |> then(fn list -> if cursor, do: Keyword.put(list, :cursor, cursor), else: list end)

    page = SlackAPI.list_user_conversation_page(inst, opts)

    page_count =
      page
      |> Map.get("channels", [])
      |> List.wrap()
      |> Enum.reject(&(&1["is_archived"] == true))
      |> length()

    next_total = total + page_count
    next_cursor = trim(page["next_cursor"])

    cond do
      next_cursor == "" ->
        {next_total, false, nil}

      pages_left == 1 ->
        {next_total, true, nil}

      true ->
        walk_joined_channels(inst, next_cursor, pages_left - 1, next_total)
    end
  end

  defp get(params, key), do: Map.get(params, key) || Map.get(params, String.to_atom(key))

  defp checked_at,
    do: SystemsClock.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp fingerprint(value) do
    :crypto.hash(:sha256, value)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 12)
  end

  defp trim(nil), do: ""
  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value |> to_string() |> String.trim()
end
