defmodule SalixStore.OAuth.LarkSuite.OrgPolicy do
  @moduledoc """
  Runtime lookup for an organization's `BridgeForTeams.MemberImPolicy` from a
  Salix Group id (`group_id`), with zero compile-time dependency on
  `comma_core` or `bridge_for_teams_*`.

  Returns:
    * `{:ok, :not_team}` when `group_id` is not a Team Workspace (personal
      Workspace, standalone Group, or when `Comma.Workspaces` is not loaded);
    * `{:ok, {:team, policy}}` when the Team Workspace's live organization
      policy was fetched;
    * `{:error, :org_policy_unavailable}` when `group_id` is a Team Workspace
      (or workspace lookup failed) and the organization policy could not be
      verified — callers MUST fail closed.
  """

  @type policy :: %{
          require_directory_email_match: boolean(),
          personal_im_attribution_suffix: boolean(),
          disabled_personal_im_capabilities: [String.t()]
        }

  @control_char_regex ~r/[\x00-\x1F\x7F]/
  @max_decode_rounds 5
  @malformed_percent_regex ~r/%(?![0-9A-Fa-f]{2})/

  @feishu_im_send_scopes ["im:message", "im:message.send_as_user"]
  @slack_im_send_scopes ~w(
    chat:write
    chat:write.public
    chat:write.customize
    chat:write:user
    files:write
    files:write:user
    channels:write
    groups:write
    im:write
    mpim:write
    reactions:write
    pins:write
    bookmarks:write
    reminders:write
    users.profile:write
    canvases:write
    usergroups:write
    calls:write
    remote_files:write
    dnd:write
    stars:write
    post
    client
  )
  @slack_core_rpcs MapSet.new(~w(auth.test api.test auth.teams.list))
  @slack_readonly_rpcs MapSet.new(~w(
    auth.test
    api.test
    auth.teams.list
    conversations.list
    conversations.info
    conversations.history
    conversations.replies
    conversations.members
    users.conversations
    users.list
    users.info
    users.lookupbyemail
    users.getpresence
    users.identity
    users.profile.get
    search.messages
    search.files
    search.all
    files.list
    files.info
    files.remote.list
    files.remote.info
    team.info
    team.profile.get
    emoji.list
    reactions.get
    reactions.list
    pins.list
    bookmarks.list
    reminders.list
    reminders.info
    usergroups.list
    usergroups.users.list
    dnd.info
    dnd.teaminfo
    stars.list
  ))

  @spec for_group(String.t() | nil) ::
          {:ok, :not_team | {:team, policy()}} | {:error, :org_policy_unavailable}
  def for_group(group_id) when is_binary(group_id) and group_id != "" do
    workspaces = SystemsRuntime.get_env(:salix_agent, :workspaces_mod, :"Elixir.Comma.Workspaces")

    if Code.ensure_loaded?(workspaces) and function_exported?(workspaces, :get_by_group, 1) do
      case apply(workspaces, :get_by_group, [group_id]) do
        {:ok, %{"kind" => "team", "org_id" => org_id}}
        when is_binary(org_id) and org_id != "" ->
          fetch_cft_policy(org_id)

        {:ok, %{"kind" => "team"}} ->
          {:error, :org_policy_unavailable}

        {:ok, _other} ->
          {:ok, :not_team}

        {:error, :not_found} ->
          {:ok, :not_team}

        {:error, _reason} ->
          {:error, :org_policy_unavailable}

        _other ->
          {:error, :org_policy_unavailable}
      end
    else
      {:ok, :not_team}
    end
  rescue
    _ ->
      {:error, :org_policy_unavailable}
  catch
    _, _ -> {:error, :org_policy_unavailable}
  end

  def for_group(_group_id), do: {:ok, :not_team}

  @doc """
  Returns `{:ok, owner_user_id}` only when `group_id` is an active sole-owner
  personal Workspace (`kind in ["standard", "guest"]`). Fails closed (`:none`)
  for Team Workspaces, multi-member Workspaces, inactive Workspaces,
  standalone Groups, missing modules, or lookup errors.
  """
  @spec personal_sole_owner_user_id(String.t() | nil) :: {:ok, String.t()} | :none
  def personal_sole_owner_user_id(group_id) when is_binary(group_id) and group_id != "" do
    workspaces = SystemsRuntime.get_env(:salix_agent, :workspaces_mod, :"Elixir.Comma.Workspaces")

    if Code.ensure_loaded?(workspaces) and
         function_exported?(workspaces, :get_by_group, 1) and
         function_exported?(workspaces, :sole_owner_user_id, 1) and
         not privacy_group?(group_id) do
      with {:ok, %{"kind" => kind, "status" => "active"}} when kind in ["standard", "guest"] <-
             apply(workspaces, :get_by_group, [group_id]),
           {:ok, owner_uid} when is_binary(owner_uid) and owner_uid != "" <-
             apply(workspaces, :sole_owner_user_id, [group_id]) do
        {:ok, owner_uid}
      else
        _ -> :none
      end
    else
      :none
    end
  rescue
    _ -> :none
  catch
    _, _ -> :none
  end

  def personal_sole_owner_user_id(_group_id), do: :none

  defp privacy_group?(group_id) do
    case SalixStore.CasRecord.get(SalixStore.Keys.ctl_group(group_id), :invalid_group) do
      {:ok, %{"project_kind" => "privacy"}} -> true
      _ -> false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  @doc """
  Returns `true` only when `group_id` is an active sole-owner personal
  Workspace (`kind in ["standard", "guest"]`). Fails closed (`false`) for Team
  Workspaces, multi-member Workspaces, inactive Workspaces, standalone Groups,
  missing modules, or lookup errors.
  """
  @spec personal_sole_owner_group?(String.t() | nil) :: boolean()
  def personal_sole_owner_group?(group_id),
    do: match?({:ok, _}, personal_sole_owner_user_id(group_id))

  @spec capability_disabled?(policy(), String.t()) :: boolean()
  def capability_disabled?(%{disabled_personal_im_capabilities: disabled}, capability)
      when is_list(disabled) and is_binary(capability) do
    capability in disabled
  end

  def capability_disabled?(_policy, _capability), do: false

  @doc """
  Single-authority check for `<provider>-member` OAuth connections against the
  organization's `require_directory_email_match` policy. Fails closed when the
  team policy cannot be fetched.
  """
  @spec check_member_connection(String.t() | nil, map() | nil) ::
          {:ok, :not_team | {:team, policy()}}
          | {:error, :directory_email_verification_required | :org_policy_unavailable}
  def check_member_connection(group_id, conn_record) do
    verified? =
      is_map(conn_record) and conn_record["verification_method"] == "device_directory_email"

    case for_group(group_id) do
      {:ok, :not_team} ->
        {:ok, :not_team}

      {:error, :org_policy_unavailable} ->
        if verified?,
          do: {:error, :org_policy_unavailable},
          else: {:error, :directory_email_verification_required}

      {:ok, {:team, policy}} ->
        if policy.require_directory_email_match == true and not verified? do
          {:error, :directory_email_verification_required}
        else
          {:ok, {:team, policy}}
        end
    end
  end

  @doc """
  True when `conn` holds any IM send/write scope for `provider`.
  Accepts `conn["scopes"]` as a list of strings, a whitespace-separated string,
  or a comma-separated string.
  """
  @spec has_member_im_send_scope?(String.t(), map() | term()) :: boolean()
  def has_member_im_send_scope?(provider, conn)
      when provider in ["feishu", "lark"] and is_map(conn) do
    conn |> normalized_scopes() |> Enum.any?(&(&1 in @feishu_im_send_scopes))
  end

  def has_member_im_send_scope?("slack", conn) when is_map(conn) do
    conn
    |> normalized_scopes()
    |> Enum.any?(fn scope ->
      scope in @slack_im_send_scopes or slack_write_scope?(scope)
    end)
  end

  def has_member_im_send_scope?(_provider, _conn), do: false

  defp normalized_scopes(%{"scopes" => scopes}), do: normalized_scopes(scopes)

  defp normalized_scopes(list) when is_list(list) do
    Enum.flat_map(list, fn
      s when is_binary(s) -> String.split(s, ~r/[\s,]+/, trim: true)
      _ -> []
    end)
  end

  defp normalized_scopes(str) when is_binary(str) do
    String.split(str, ~r/[\s,]+/, trim: true)
  end

  defp normalized_scopes(_other), do: []

  defp slack_write_scope?(scope) when is_binary(scope) do
    lower = String.downcase(String.trim(scope))
    String.ends_with?(lower, ":write") or String.contains?(lower, ":write.")
  end

  defp slack_write_scope?(_scope), do: false

  @doc """
  Checks an HTTP method and path against a fetched team policy's
  `disabled_personal_im_capabilities`. Always refuses invalid paths and IM-send
  write paths (directing callers to `personal_im.send_message`), and fails
  closed on unclassified paths when any capability is disabled.
  """
  @spec check_member_path(policy(), String.t(), String.t()) ::
          :ok
          | {:error,
             {:capability_disabled, String.t()}
             | :unclassified_path_blocked
             | :im_send_requires_personal_im_tool
             | :invalid_member_path
             | :org_policy_unavailable}
  def check_member_path(%{disabled_personal_im_capabilities: disabled} = policy, method, path)
      when is_list(disabled) do
    case decode_and_normalize_path(path || "") do
      :invalid ->
        {:error, :invalid_member_path}

      {:ok, normalized} ->
        if String.contains?(normalized, [";", "?", "#"]) do
          {:error, :invalid_member_path}
        else
          capability = path_capability(method, normalized)

          cond do
            capability == :core ->
              :ok

            is_binary(capability) and capability_disabled?(policy, capability) ->
              {:error, {:capability_disabled, capability}}

            capability == "im_speak" ->
              {:error, :im_send_requires_personal_im_tool}

            disabled != [] and is_nil(capability) ->
              {:error, :unclassified_path_blocked}

            true ->
              :ok
          end
        end
    end
  end

  def check_member_path(_policy, _method, _path), do: {:error, :org_policy_unavailable}

  @doc """
  Checks a Slack HTTP `(method, host, path)` against a fetched team policy.
  Allows only core/read-only Slack Web API RPCs (and `GET`/`HEAD` on
  `files.slack.com`), enforces `im_read`/`im_speak` disables, and directs
  all writes/unlisted RPCs to `personal_im.send_message`.
  """
  @spec check_slack_member_path(policy(), String.t(), String.t() | nil, String.t()) ::
          :ok
          | {:error,
             {:capability_disabled, String.t()}
             | :im_send_requires_personal_im_tool
             | :invalid_member_path
             | :org_policy_unavailable}
  def check_slack_member_path(
        %{disabled_personal_im_capabilities: disabled} = policy,
        method,
        host,
        path
      )
      when is_list(disabled) do
    http_method = method |> to_string() |> String.trim() |> String.upcase()
    normalized_host = (host || "") |> to_string() |> String.trim() |> String.downcase()

    if normalized_host == "files.slack.com" do
      if http_method in ["GET", "HEAD"] do
        if capability_disabled?(policy, "im_read"),
          do: {:error, {:capability_disabled, "im_read"}},
          else: :ok
      else
        {:error, :im_send_requires_personal_im_tool}
      end
    else
      if http_method not in ["GET", "HEAD", "POST"] do
        {:error, :im_send_requires_personal_im_tool}
      else
        check_slack_api_rpc(policy, http_method, path || "")
      end
    end
  end

  def check_slack_member_path(_policy, _method, _host, _path),
    do: {:error, :org_policy_unavailable}

  defp check_slack_api_rpc(policy, http_method, path) do
    case decode_and_normalize_path(path) do
      :invalid ->
        {:error, :invalid_member_path}

      {:ok, normalized} ->
        cond do
          String.contains?(normalized, [";", "?", "#"]) ->
            {:error, :invalid_member_path}

          not String.starts_with?(normalized, "/api/") ->
            {:error, :invalid_member_path}

          true ->
            rpc = binary_part(normalized, 5, byte_size(normalized) - 5)

            cond do
              rpc == "" or String.contains?(rpc, "/") ->
                {:error, :invalid_member_path}

              MapSet.member?(@slack_core_rpcs, rpc) ->
                :ok

              (rpc == "chat.getpermalink" and http_method in ["GET", "HEAD"]) or
                  MapSet.member?(@slack_readonly_rpcs, rpc) ->
                if capability_disabled?(policy, "im_read"),
                  do: {:error, {:capability_disabled, "im_read"}},
                  else: :ok

              true ->
                if capability_disabled?(policy, "im_speak"),
                  do: {:error, {:capability_disabled, "im_speak"}},
                  else: {:error, :im_send_requires_personal_im_tool}
            end
        end
    end
  end

  @doc """
  Checks only the path capability policy for `group_id` when the caller
  verifies the connection separately (e.g., `web.http_request` prior to
  `OAuthCredentials.resolve_for_call/3`). Fails closed on policy lookup error.
  """
  @spec check_member_path_for_group(String.t() | nil, String.t(), String.t()) ::
          :ok
          | {:error,
             :org_policy_unavailable
             | {:capability_disabled, String.t()}
             | :unclassified_path_blocked
             | :im_send_requires_personal_im_tool
             | :invalid_member_path}
  def check_member_path_for_group(group_id, method, path) do
    case for_group(group_id) do
      {:ok, :not_team} -> :ok
      {:ok, {:team, policy}} -> check_member_path(policy, method, path)
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Checks Slack Web API path policy for `group_id`. Fails closed on policy
  lookup error.
  """
  @spec check_slack_member_path_for_group(
          String.t() | nil,
          String.t(),
          String.t() | nil,
          String.t()
        ) ::
          :ok
          | {:error,
             :org_policy_unavailable
             | {:capability_disabled, String.t()}
             | :im_send_requires_personal_im_tool
             | :invalid_member_path}
  def check_slack_member_path_for_group(group_id, method, host, path) do
    case for_group(group_id) do
      {:ok, :not_team} -> :ok
      {:ok, {:team, policy}} -> check_slack_member_path(policy, method, host, path)
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Single-RPC check combining `require_directory_email_match` and
  `disabled_personal_im_capabilities` for an outbound `<provider>-member` HTTP
  request.
  """
  @spec check_member_request(String.t() | nil, map(), String.t(), String.t()) ::
          :ok
          | {:error,
             :directory_email_verification_required
             | :org_policy_unavailable
             | {:capability_disabled, String.t()}
             | :unclassified_path_blocked
             | :im_send_requires_personal_im_tool
             | :invalid_member_path}
  def check_member_request(group_id, conn_record, method, path) do
    case check_member_connection(group_id, conn_record) do
      {:ok, :not_team} -> :ok
      {:ok, {:team, policy}} -> check_member_path(policy, method, path)
      {:error, _reason} = error -> error
    end
  end

  defp fetch_cft_policy(org_id) do
    cft_bridge = :"Elixir.Comma.Ports.CftBridge"

    if Code.ensure_loaded?(cft_bridge) and function_exported?(cft_bridge, :member_im_policy, 1) do
      case apply(cft_bridge, :member_im_policy, [org_id]) do
        {:ok, %{} = policy} ->
          disabled =
            policy
            |> Map.get(:disabled_personal_im_capabilities, [])
            |> List.wrap()
            |> Enum.filter(&is_binary/1)
            |> Enum.uniq()
            |> Enum.sort()

          {:ok,
           {:team,
            %{
              require_directory_email_match: policy[:require_directory_email_match] == true,
              personal_im_attribution_suffix: policy[:personal_im_attribution_suffix] == true,
              disabled_personal_im_capabilities: disabled
            }}}

        _error ->
          {:error, :org_policy_unavailable}
      end
    else
      {:ok, :not_team}
    end
  end

  @doc """
  Fixed-point percent-decodes `path` (up to #{@max_decode_rounds} rounds),
  rejects null bytes and ASCII control characters, lowercases, collapses
  repeated slashes, resolves `.`/`..` segments, and trims trailing slashes.

  Returns `{:ok, normalized_path}` or `:invalid` (fail-closed on malformed
  percent-encoding, nested encoding exceeding #{@max_decode_rounds} rounds, or
  control characters).
  """
  @spec decode_and_normalize_path(term()) :: {:ok, String.t()} | :invalid
  def decode_and_normalize_path(path) when is_binary(path) do
    if Regex.match?(@control_char_regex, path) do
      :invalid
    else
      case decode_percent_fixed_point(path, @max_decode_rounds) do
        {:ok, decoded} ->
          if Regex.match?(@control_char_regex, decoded) do
            :invalid
          else
            normalized =
              decoded
              |> String.downcase()
              |> String.replace(~r{/+}, "/")
              |> resolve_dot_segments()
              |> String.trim_trailing("/")

            {:ok, normalized}
          end

        :invalid ->
          :invalid
      end
    end
  end

  def decode_and_normalize_path(_path), do: :invalid

  @doc """
  Maps `(method, normalized_path)` under `/open-apis/` to `:core` (always
  allowed identity self-check such as `/open-apis/authen/v1/user_info`), a
  controllable Feishu/Lark capability pack name (`"im_read"`, `"im_speak"`,
  `"tables_read"`, `"meetings_read"`, `"calendar"`, `"directory_read"`,
  `"docs_read"`, `"docs_write"`), or `nil` when the path is not classified
  under a controllable capability or contains delimiters (`;`, `?`, `#`).
  """
  @spec path_capability(term(), term()) :: :core | String.t() | nil
  def path_capability(method, normalized_path) when is_binary(normalized_path) do
    http_method = method |> to_string() |> String.trim() |> String.upcase()
    path = normalized_path |> String.downcase() |> String.trim_trailing("/")

    cond do
      String.contains?(path, [";", "?", "#"]) ->
        nil

      path == "/open-apis/authen/v1/user_info" ->
        :core

      path == "/open-apis/search/v2/message" or
          String.starts_with?(path, "/open-apis/search/v2/message/") ->
        "im_read"

      path == "/open-apis/im" or String.starts_with?(path, "/open-apis/im/") or
        path == "/open-apis/message" or String.starts_with?(path, "/open-apis/message/") ->
        if http_method in ["GET", "HEAD"], do: "im_read", else: "im_speak"

      path == "/open-apis/bitable" or String.starts_with?(path, "/open-apis/bitable/") or
        path == "/open-apis/sheets" or String.starts_with?(path, "/open-apis/sheets/") ->
        "tables_read"

      path == "/open-apis/vc" or String.starts_with?(path, "/open-apis/vc/") ->
        if http_method not in ["GET", "HEAD"] and String.contains?(path, "/message"),
          do: "im_speak",
          else: "meetings_read"

      path == "/open-apis/minutes" or String.starts_with?(path, "/open-apis/minutes/") ->
        "meetings_read"

      path == "/open-apis/calendar" or String.starts_with?(path, "/open-apis/calendar/") ->
        "calendar"

      path == "/open-apis/contact" or String.starts_with?(path, "/open-apis/contact/") or
        path == "/open-apis/directory" or String.starts_with?(path, "/open-apis/directory/") ->
        "directory_read"

      path == "/open-apis/search/v2/doc_wiki" or
        String.starts_with?(path, "/open-apis/search/v2/doc_wiki/") or
        path == "/open-apis/suite/docs-api" or
          String.starts_with?(path, "/open-apis/suite/docs-api/") ->
        "docs_read"

      path == "/open-apis/docx" or String.starts_with?(path, "/open-apis/docx/") or
        path == "/open-apis/doc" or String.starts_with?(path, "/open-apis/doc/") or
        path == "/open-apis/docs" or String.starts_with?(path, "/open-apis/docs/") or
        path == "/open-apis/wiki" or String.starts_with?(path, "/open-apis/wiki/") or
        path == "/open-apis/drive" or String.starts_with?(path, "/open-apis/drive/") ->
        if http_method in ["GET", "HEAD"], do: "docs_read", else: "docs_write"

      true ->
        nil
    end
  end

  def path_capability(_method, _normalized_path), do: nil

  defp decode_percent_fixed_point(path, 0) do
    if Regex.match?(@malformed_percent_regex, path) do
      :invalid
    else
      decoded = URI.decode(path)
      if decoded == path, do: {:ok, path}, else: :invalid
    end
  rescue
    ArgumentError -> :invalid
  end

  defp decode_percent_fixed_point(path, remaining) do
    if Regex.match?(@malformed_percent_regex, path) do
      :invalid
    else
      decoded = URI.decode(path)

      if decoded == path do
        {:ok, decoded}
      else
        decode_percent_fixed_point(decoded, remaining - 1)
      end
    end
  rescue
    ArgumentError -> :invalid
  end

  defp resolve_dot_segments(path) do
    segments =
      path
      |> String.split("/", trim: true)
      |> Enum.reduce([], fn
        ".", acc -> acc
        "..", [] -> []
        "..", [_ | rest] -> rest
        seg, acc -> [seg | acc]
      end)
      |> Enum.reverse()

    "/" <> Enum.join(segments, "/")
  end
end
