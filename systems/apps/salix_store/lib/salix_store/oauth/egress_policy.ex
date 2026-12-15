defmodule SalixStore.OAuth.EgressPolicy do
  @moduledoc """
  Single source of truth for Feishu / Lark `<provider>-member` and Slack `xoxp-`
  outbound egress policy shared by `SalixAgent.Tools.HttpRequest`,
  `SalixAgent.OAuthCredentials`, and `SalixWeb.OAuthEgressProxy`.

  Enforces:
    * IM send scope classification (`im:message`, `im:message.send_as_user` for
      Feishu/Lark; `chat:write` for Slack);
    * Fixed-point percent-decoding (up to 5 rounds), control-character rejection,
      case folding, slash collapsing, and dot-segment resolution;
    * Proxy path allowlist (`/open-apis/...` for Feishu/Lark, `/api/...` for
      Slack);
    * Hard fail-closed blocking of non-`GET`/`HEAD` requests to Feishu / Lark
      IM send, reply, forward, and batch-send endpoints, and ALL HTTP methods
      (including `GET`/`HEAD`) to Slack `/api/chat.*` (except read-only
      `GET`/`HEAD /api/chat.getPermalink`) and `/api/files.completeUploadExternal`;
    * Official upstream API host binding (`open.feishu.cn` / `open.larksuite.com`
      / `slack.com`) with test-only `:oauth_endpoint_overrides` `"api_url"`
      support.
  """

  alias SalixStore.OAuth.Adapter

  @member_im_send_scopes ["im:message", "im:message.send_as_user"]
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
  @default_upstream_base_urls %{
    "feishu" => "https://open.feishu.cn",
    "lark" => "https://open.larksuite.com",
    "slack" => "https://slack.com"
  }
  @control_char_regex ~r/[\x00-\x1F\x7F]/
  @max_decode_rounds 5

  @doc "Scopes that grant IM send/write capability on a personal IM connection."
  @spec member_im_send_scopes(String.t()) :: [String.t()]
  def member_im_send_scopes(provider) when provider in ["feishu", "lark"],
    do: @member_im_send_scopes

  def member_im_send_scopes("slack"), do: @slack_im_send_scopes

  def member_im_send_scopes(_provider), do: []

  @doc """
  Normalizes OAuth scopes from a connection map (via `conn["scopes"]`) or raw
  list/string value into a flat list of scope strings (supporting list,
  whitespace-separated, and comma-separated formats).
  """
  @spec normalized_scopes(map() | list() | String.t() | term()) :: [String.t()]
  def normalized_scopes(%{"scopes" => scopes}), do: normalized_scopes(scopes)

  def normalized_scopes(list) when is_list(list) do
    Enum.flat_map(list, fn
      s when is_binary(s) -> String.split(s, ~r/[\s,]+/, trim: true)
      _ -> []
    end)
  end

  def normalized_scopes(str) when is_binary(str) do
    String.split(str, ~r/[\s,]+/, trim: true)
  end

  def normalized_scopes(_other), do: []

  @doc """
  True when `conn` holds any IM send/write scope for `provider`.
  Accepts `conn["scopes"]` as a list of strings, a whitespace-separated string,
  or a comma-separated string.
  """
  @spec has_member_im_send_scope?(String.t(), map() | term()) :: boolean()
  def has_member_im_send_scope?(provider, conn)
      when provider in ["feishu", "lark", "slack"] and is_map(conn) do
    im_scopes = member_im_send_scopes(provider)
    scopes = normalized_scopes(conn)

    Enum.any?(scopes, fn scope ->
      scope in im_scopes or
        (provider == "slack" and slack_write_scope?(scope))
    end)
  end

  def has_member_im_send_scope?(_provider, _conn), do: false

  defp slack_write_scope?(scope) when is_binary(scope) do
    lower = String.downcase(String.trim(scope))
    String.ends_with?(lower, ":write") or String.contains?(lower, ":write.")
  end

  defp slack_write_scope?(_scope), do: false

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
  True when `path` is valid and normalizes under `/open-apis/` for `feishu`/`lark`
  or `/api/` for `slack`.
  """
  @spec allowed_proxy_path?(String.t(), term()) :: boolean()
  def allowed_proxy_path?(provider, path)
      when provider in ["feishu", "lark"] and is_binary(path) do
    case decode_and_normalize_path(path) do
      {:ok, normalized} -> String.starts_with?(normalized, "/open-apis/")
      :invalid -> false
    end
  end

  def allowed_proxy_path?("slack", path) when is_binary(path) do
    case decode_and_normalize_path(path) do
      {:ok, normalized} -> String.starts_with?(normalized, "/api/")
      :invalid -> false
    end
  end

  def allowed_proxy_path?(_provider, _path), do: false

  @doc """
  True when a personal IM request to `(method, path)` must be blocked because
  it targets IM write endpoints:
    * For `feishu`/`lark`: non-`GET`/`HEAD` requests to IM send, reply,
      forward, or batch-send endpoints.
    * For `slack`: ALL HTTP methods (Slack Web API accepts `GET` parameters for
      message writes) to `/api/chat.*` — except read-only `GET`/`HEAD
      /api/chat.getPermalink` — and `/api/files.completeUploadExternal`.

  Fails closed (`true`) when `path` fails percent-decoding or contains control
  characters or `;`, `?`, `#`.
  """
  @spec blocked_member_im_path?(String.t(), term(), term()) :: boolean()
  def blocked_member_im_path?(provider, method, path) when provider in ["feishu", "lark"] do
    http_method = method |> to_string() |> String.trim() |> String.upcase()

    cond do
      http_method in ["GET", "HEAD"] ->
        false

      is_binary(path) ->
        case decode_and_normalize_path(path) do
          {:ok, normalized} ->
            String.contains?(normalized, [";", "?", "#"]) or
              normalized == "/open-apis/im" or
              String.starts_with?(normalized, "/open-apis/im/") or
              normalized == "/open-apis/message" or
              String.starts_with?(normalized, "/open-apis/message/") or
              (String.starts_with?(normalized, "/open-apis/vc/") and
                 String.contains?(normalized, "/message"))

          :invalid ->
            true
        end

      true ->
        false
    end
  end

  def blocked_member_im_path?("slack", method, path) when is_binary(path) do
    http_method = method |> to_string() |> String.trim() |> String.upcase()

    if http_method not in ["GET", "HEAD", "POST"] do
      true
    else
      case decode_and_normalize_path(path) do
        {:ok, normalized} ->
          cond do
            String.contains?(normalized, [";", "?", "#"]) ->
              true

            not String.starts_with?(normalized, "/api/") ->
              true

            true ->
              rpc = binary_part(normalized, 5, byte_size(normalized) - 5)

              cond do
                rpc == "" or String.contains?(rpc, "/") ->
                  true

                rpc == "chat.getpermalink" ->
                  http_method not in ["GET", "HEAD"]

                MapSet.member?(@slack_readonly_rpcs, rpc) ->
                  false

                true ->
                  true
              end
          end

        :invalid ->
          true
      end
    end
  end

  def blocked_member_im_path?("slack", _method, _path), do: true

  def blocked_member_im_path?(_provider, _method, _path), do: false

  @doc """
  Maps `(method, normalized_path)` under `/open-apis/` to `:core` (always
  allowed identity self-check such as `/open-apis/authen/v1/user_info`), a
  controllable Feishu/Lark capability pack name (`"im_read"`, `"tables_read"`,
  `"meetings_read"`, `"calendar"`, `"directory_read"`, `"docs_read"`,
  `"docs_write"`), or `nil` when the path is not classified under a
  controllable capability.
  """
  @spec path_capability(term(), term()) :: :core | String.t() | nil
  def path_capability(method, normalized_path) when is_binary(normalized_path) do
    http_method = method |> to_string() |> String.trim() |> String.upcase()
    path = normalized_path |> String.downcase() |> String.trim_trailing("/")

    cond do
      path == "/open-apis/authen/v1/user_info" ->
        :core

      path == "/open-apis/im" or String.starts_with?(path, "/open-apis/im/") or
        path == "/open-apis/search/v2/message" or
          String.starts_with?(path, "/open-apis/search/v2/message/") ->
        "im_read"

      path == "/open-apis/bitable" or String.starts_with?(path, "/open-apis/bitable/") or
        path == "/open-apis/sheets" or String.starts_with?(path, "/open-apis/sheets/") ->
        "tables_read"

      path == "/open-apis/vc" or String.starts_with?(path, "/open-apis/vc/") or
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

  @doc """
  Validates and sanitizes an upstream path for forwarding while preserving
  case-sensitive Feishu/Lark resource tokens (document IDs, chat IDs, etc.).

  Rejects control characters, whitespace, backslashes, dot segments (`.`/`..`),
  and percent-encoded slashes/backslashes/dots (`%2e`/`%2f`/`%5c`) so the
  upstream server cannot interpret the path differently from `decode_and_normalize_path/1`.
  """
  @spec sanitize_forward_path(String.t(), term()) :: {:ok, String.t()} | {:error, :invalid_path}
  def sanitize_forward_path(provider, raw_path)
      when provider in ["feishu", "lark", "slack"] and is_binary(raw_path) do
    required_prefix = if provider == "slack", do: "/api/", else: "/open-apis/"

    cond do
      not allowed_proxy_path?(provider, raw_path) ->
        {:error, :invalid_path}

      not Regex.match?(~r/\A[\x21-\x7E]+\z/, raw_path) ->
        {:error, :invalid_path}

      String.contains?(raw_path, ["\\", ";", "?", "#"]) ->
        {:error, :invalid_path}

      Regex.match?(~r/%2[ef]|%5c|%3[bf]|%23|%25/i, raw_path) ->
        {:error, :invalid_path}

      true ->
        collapsed = String.replace(raw_path, ~r{/+}, "/")
        segments = String.split(collapsed, "/", trim: true)

        if Enum.any?(segments, &(&1 in [".", ".."])) do
          {:error, :invalid_path}
        else
          if String.starts_with?(String.downcase(collapsed), required_prefix) do
            {:ok, collapsed}
          else
            {:error, :invalid_path}
          end
        end
    end
  end

  def sanitize_forward_path(_provider, _raw_path), do: {:error, :invalid_path}

  @doc """
  Official upstream API origin for `provider` (`"feishu"` -> `"https://open.feishu.cn"`,
  `"lark"` -> `"https://open.larksuite.com"`, `"slack"` -> `"https://slack.com"`),
  honoring only test/config `SalixStore.OAuth.Adapter.endpoint(provider, "api_url", default)`
  normalized to its `scheme://host[:port]` origin.
  """
  @spec upstream_base_url(String.t()) :: String.t() | nil
  def upstream_base_url(provider) when provider in ["feishu", "lark", "slack"] do
    default = Map.fetch!(@default_upstream_base_urls, provider)

    case Adapter.endpoint(provider, "api_url", default) do
      url when is_binary(url) and url != "" ->
        normalize_origin(url, default)

      _ ->
        default
    end
  end

  def upstream_base_url(_provider), do: nil

  defp normalize_origin(url, default) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        default_port? =
          (scheme == "https" and port == 443) or (scheme == "http" and port == 80)

        if is_integer(port) and not default_port?,
          do: "#{scheme}://#{host}:#{port}",
          else: "#{scheme}://#{host}"

      _ ->
        default
    end
  end

  @malformed_percent_regex ~r/%(?![0-9A-Fa-f]{2})/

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
