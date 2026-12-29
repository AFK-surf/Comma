defmodule SalixIM.ProactiveScope do
  @moduledoc """
  Canonical, human-readable scope derivation for proactive reminders so repeated
  owner dismissals can deterministically offer one-tap mute or brief-only rules
  without ever muting 1:1 Slack DMs or exposing raw provider IDs.

  Supported scopes:
    * `slack_channel:<channel_id>` — Slack group/public/private channels (`C*` / `G*`, never `D*` DMs)
    * `feishu_chat:<open_chat_id>` — Feishu group chats (`oc_*` with verified `chatType == "group"`, never `p2p` DMs)
    * `lark_chat:<open_chat_id>` — Lark group chats (`oc_*` with verified `chatType == "group"`, never `p2p` DMs)
    * `github_repo:<owner>/<repo>` — GitHub repositories (lowercase)
    * `mail_sender:<email>` — single untruncated RFC 5322 email sender (`< 160` chars)
    * `site_host:<host>` — normalized lowercase web host (e.g. `notion.so`, `docs.google.com`)
  """

  @slack_host_re ~r/^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+slack\.com$/i
  @slack_group_channel_re ~r</archives/([CG][A-Z0-9]{7,31})/p\d+(?:$|[/?#])>
  @slack_channel_id_re ~r/^[CG][A-Z0-9]{7,31}$/
  @raw_slack_id_re ~r/^[CDGWU][A-Z0-9]{7,31}$/
  @feishu_lark_chat_id_re ~r/^oc_[A-Za-z0-9]+$/
  @feishu_lark_chat_url_hosts %{
    "applink.feishu.cn" => "feishu",
    "applink.larksuite.com" => "lark"
  }
  @raw_feishu_id_re ~r/^(?:oc|ou|om|omt)_[A-Za-z0-9]+$/i
  @github_repo_re ~r/^\/([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+)(?:\/(?:issues|pull|discussions|actions|commit|releases)(?:\/|$)|$)/i
  @angle_mailbox_re ~r/^(?:"(?:[^"\\]|\\.)*"|[^<>,"]*)\s*<([A-Za-z0-9._%+'-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})>\s*$/u
  @bare_mailbox_re ~r/^\s*([A-Za-z0-9._%+'-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})\s*$/
  @site_host_re ~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+\z/
  @doc_site_hosts MapSet.new(~w(notion.so docs.google.com drive.google.com))
  @feishu_lark_doc_path_re ~r/\A\/(?:docx|docs|wiki|sheets|base|minutes|mindnotes)(?:\/|$)/i
  @feishu_lark_non_doc_path_re ~r/\A\/(?:messenger|mail|client\/chat|client\/message)(?:\/|$)/i
  @valid_key_re ~r/\A(?:slack_channel:[CG][A-Z0-9]{7,31}|feishu_chat:oc_[A-Za-z0-9]+|lark_chat:oc_[A-Za-z0-9]+|github_repo:[a-z0-9_.-]+\/[a-z0-9_.-]+|mail_sender:[a-z0-9._%+'-]+@[a-z0-9.-]+\.[a-z]{2,}|site_host:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+)\z/
  @sender_display_slice_limit 160

  @doc "Whether `key` is a valid canonical proactive scope key."
  @spec valid_key?(term()) :: boolean()
  def valid_key?(key) when is_binary(key),
    do: byte_size(key) in 1..180 and Regex.match?(@valid_key_re, key)

  def valid_key?(_), do: false

  @doc "Whether `scope` carries both a valid canonical `key` and a clean human `label`."
  @spec valid_scope?(term()) :: boolean()
  def valid_scope?(scope), do: is_map(compact(scope))

  @doc "Normalizes and bounds a scope map, or returns `nil` if invalid."
  @spec compact(term()) :: map() | nil
  def compact(%{"key" => "slack_channel:" <> chan_id = key, "label" => label}) do
    with true <- valid_key?(key),
         clean when is_binary(clean) <- human_slack_channel_label(label, chan_id) do
      %{"key" => key, "label" => clean}
    else
      _ -> nil
    end
  end

  def compact(%{"key" => "feishu_chat:" <> chat_id = key, "label" => label}) do
    with true <- valid_key?(key),
         clean when is_binary(clean) <- human_lark_chat_label(label, chat_id) do
      %{"key" => key, "label" => clean}
    else
      _ -> nil
    end
  end

  def compact(%{"key" => "lark_chat:" <> chat_id = key, "label" => label}) do
    with true <- valid_key?(key),
         clean when is_binary(clean) <- human_lark_chat_label(label, chat_id) do
      %{"key" => key, "label" => clean}
    else
      _ -> nil
    end
  end

  def compact(%{"key" => key, "label" => label}) do
    with true <- valid_key?(key),
         clean when is_binary(clean) <- clean_label(label) do
      %{"key" => key, "label" => clean}
    else
      _ -> nil
    end
  end

  def compact(_), do: nil

  @doc """
  Extracts a promptable `%{"key" => key, "label" => label}` from a proactive item,
  returning `nil` if the item does not belong to a promptable scope or lacks a
  human-readable channel label (never exposing raw Slack channel IDs).
  """
  @spec from_item(term()) :: map() | nil
  def from_item(item) when is_map(item) do
    url = item["url"]
    facts = if is_map(item["facts"]), do: item["facts"], else: %{}
    toolkit = item["toolkit"]

    cond do
      slack_channel = parse_slack_channel(url) ->
        case human_slack_channel_label(facts["channelName"], slack_channel) do
          label when is_binary(label) ->
            %{"key" => "slack_channel:" <> slack_channel, "label" => label}

          _ ->
            nil
        end

      lark_chat = parse_lark_group_chat(url, facts) ->
        {provider, chat_id} = lark_chat

        case human_lark_chat_label(facts["channelName"], chat_id) do
          label when is_binary(label) ->
            %{"key" => "#{provider}_chat:#{chat_id}", "label" => label}

          _ ->
            nil
        end

      repo = parse_github_repo(url) ->
        %{"key" => "github_repo:" <> String.downcase(repo), "label" => clean_label(repo)}
        |> compact()

      mail_item?(toolkit, url) ->
        case parse_single_mailbox(first_non_empty(facts["from"], facts["sender"])) do
          email when is_binary(email) ->
            down = String.downcase(email)
            compact(%{"key" => "mail_sender:" <> down, "label" => down})

          _ ->
            nil
        end

      doc_key = doc_site_key_from_url(url) ->
        compact(%{"key" => doc_key, "label" => String.replace_prefix(doc_key, "site_host:", "")})

      true ->
        nil
    end
  end

  def from_item(_), do: nil

  @doc """
  Extracts the canonical scope key from a proactive item for rule matching.
  Unlike `from_item/1`, this matches Slack channels by canonical channel ID even
  when a later arrival omits `facts["channelName"]`.
  """
  @spec key_from_item(term()) :: String.t() | nil
  def key_from_item(item) when is_map(item) do
    url = item["url"]
    facts = if is_map(item["facts"]), do: item["facts"], else: %{}
    toolkit = item["toolkit"]

    cond do
      slack_channel = parse_slack_channel(url) ->
        "slack_channel:" <> slack_channel

      lark_chat = parse_lark_group_chat(url, facts) ->
        {provider, chat_id} = lark_chat
        "#{provider}_chat:#{chat_id}"

      repo = parse_github_repo(url) ->
        key = "github_repo:" <> String.downcase(repo)
        if valid_key?(key), do: key

      mail_item?(toolkit, url) ->
        case parse_single_mailbox(first_non_empty(facts["from"], facts["sender"])) do
          email when is_binary(email) ->
            key = "mail_sender:" <> String.downcase(email)
            if valid_key?(key), do: key

          _ ->
            nil
        end

      doc_key = doc_site_key_from_url(url) ->
        doc_key

      true ->
        nil
    end
  end

  def key_from_item(_), do: nil

  @doc """
  Extracts a promptable scope map from a `MailInteraction` entry, preferring the
  explicitly persisted `entry["scope"]` and falling back to `source_url` + `channel`.
  """
  @spec from_entry(term()) :: map() | nil
  def from_entry(entry) when is_map(entry) do
    case compact(entry["scope"]) do
      %{} = persisted ->
        persisted

      nil ->
        url = entry["source_url"]

        cond do
          slack_channel = parse_slack_channel(url) ->
            case human_slack_channel_label(entry["channel"], slack_channel) do
              label when is_binary(label) ->
                %{"key" => "slack_channel:" <> slack_channel, "label" => label}

              _ ->
                nil
            end

          lark_chat = parse_lark_group_chat(url, entry_facts(entry)) ->
            {provider, chat_id} = lark_chat

            case human_lark_chat_label(entry["channel"], chat_id) do
              label when is_binary(label) ->
                %{"key" => "#{provider}_chat:#{chat_id}", "label" => label}

              _ ->
                nil
            end

          repo = parse_github_repo(url) ->
            compact(%{"key" => "github_repo:" <> String.downcase(repo), "label" => repo})

          doc_key = doc_site_key_from_url(url) ->
            compact(%{
              "key" => doc_key,
              "label" => String.replace_prefix(doc_key, "site_host:", "")
            })

          true ->
            nil
        end
    end
  end

  def from_entry(_), do: nil

  @doc "Extracts the canonical scope key from a `MailInteraction` entry."
  @spec key_from_entry(term()) :: String.t() | nil
  def key_from_entry(entry) when is_map(entry) do
    case compact(entry["scope"]) do
      %{"key" => key} ->
        key

      nil ->
        url = entry["source_url"]

        cond do
          slack_channel = parse_slack_channel(url) ->
            "slack_channel:" <> slack_channel

          lark_chat = parse_lark_group_chat(url, entry_facts(entry)) ->
            {provider, chat_id} = lark_chat
            "#{provider}_chat:#{chat_id}"

          repo = parse_github_repo(url) ->
            key = "github_repo:" <> String.downcase(repo)
            if valid_key?(key), do: key

          doc_key = doc_site_key_from_url(url) ->
            doc_key

          is_map(entry["tr"]) ->
            tr_entry_site_key(entry)

          true ->
            nil
        end
    end
  end

  def key_from_entry(_), do: nil

  def delivery_keys(
        %{"read" => %{"tool" => "web.read_pages", "arguments" => %{"urls" => urls}}} = entry
      )
      when is_list(urls) and length(urls) in 1..3 do
    keys =
      for url <- urls,
          is_binary(url),
          url = String.trim(url),
          key <- [key_from_entry(%{"source_url" => url}), key_from_url(url)],
          is_binary(key),
          do: key

    Enum.uniq(List.wrap(key_from_entry(entry)) ++ keys)
  end

  def delivery_keys(entry), do: List.wrap(key_from_entry(entry))

  @doc """
  Extracts a `site_host:<host>` key for supported web document workspaces
  (`notion.so`, `docs.google.com`, `drive.google.com`, and Feishu/Lark document paths).
  Rejects Feishu/Lark non-document routes such as `/messenger`, `/mail`, `/client/chat`, and `/client/message`.
  """
  @spec doc_site_key_from_url(term()) :: String.t() | nil
  def doc_site_key_from_url(url) when is_binary(url) do
    case URI.parse(String.trim(url)) do
      %URI{scheme: scheme, host: host, userinfo: nil, path: path}
      when is_binary(scheme) and is_binary(host) ->
        if String.downcase(scheme) == "https" do
          clean = host |> String.trim() |> String.downcase() |> String.replace_prefix("www.", "")

          cond do
            MapSet.member?(@doc_site_hosts, clean) ->
              "site_host:" <> clean

            feishu_or_lark_host?(clean) and feishu_lark_doc_path?(path) ->
              normalize_site_host_key(clean)

            true ->
              nil
          end
        end

      _ ->
        nil
    end
  end

  def doc_site_key_from_url(_), do: nil

  @doc """
  Normalizes a valid `https://` origin without userinfo, query, fragment, or non-root path
  to a lowercase host string, returning `nil` for invalid values.
  """
  @spec site_host_from_origin(term()) :: String.t() | nil
  def site_host_from_origin(origin) when is_binary(origin) do
    trimmed = String.trim(origin)

    if byte_size(trimmed) in 1..512 and String.valid?(trimmed) and
         not String.contains?(trimmed, <<0>>) do
      case URI.parse(trimmed) do
        %URI{
          scheme: scheme,
          host: host,
          userinfo: nil,
          path: path,
          query: nil,
          fragment: nil
        }
        when is_binary(scheme) and is_binary(host) and path in [nil, "", "/"] ->
          if String.downcase(scheme) == "https" do
            clean =
              host |> String.trim() |> String.downcase() |> String.replace_prefix("www.", "")

            if Regex.match?(@site_host_re, clean), do: clean
          end

        _ ->
          nil
      end
    end
  end

  def site_host_from_origin(_), do: nil

  defp feishu_or_lark_host?(host) do
    host == "feishu.cn" or String.ends_with?(host, ".feishu.cn") or
      host == "larksuite.com" or String.ends_with?(host, ".larksuite.com")
  end

  defp feishu_lark_doc_path?(path) when is_binary(path) do
    down = String.downcase(path)

    not String.contains?(down, ["..", "\\", "%2e"]) and
      not Regex.match?(@feishu_lark_non_doc_path_re, path) and
      Regex.match?(@feishu_lark_doc_path_re, path)
  end

  defp feishu_lark_doc_path?(_), do: false

  defp tr_entry_site_key(entry) do
    cond do
      match?("notion:" <> _, get_in(entry, ["tr", "anchor"])) ->
        "site_host:notion.so"

      match?("drive:" <> _, get_in(entry, ["tr", "anchor"])) ->
        "site_host:docs.google.com"

      true ->
        nil
    end
  end

  @doc "Extracts a `site_host:<host>` scope key from an `https` URL, or `nil` if invalid."
  @spec key_from_url(term()) :: String.t() | nil
  def key_from_url(url) when is_binary(url) do
    case URI.parse(String.trim(url)) do
      %URI{scheme: "https", host: host} when is_binary(host) ->
        normalize_site_host_key(host)

      _ ->
        nil
    end
  end

  def key_from_url(_), do: nil

  @doc """
  Extracts the canonical scope key from a parsed desktop anchor (`ProactiveRootIdentity.anchor/3`).
  Never returns a scope key for 1:1 Slack DMs (`D*`).
  """
  @spec key_from_anchor(term()) :: String.t() | nil
  def key_from_anchor(%{"type" => "slack"} = anchor) do
    chan =
      case anchor["channel"] do
        c when is_binary(c) ->
          c

        _ ->
          case anchor["key"] do
            "slack:" <> rest ->
              case String.split(rest, "/") do
                [_host, c | _] -> c
                _ -> nil
              end

            _ ->
              nil
          end
      end

    if is_binary(chan) and Regex.match?(@slack_channel_id_re, chan) do
      "slack_channel:" <> chan
    end
  end

  def key_from_anchor(%{"type" => type} = anchor) when type in ~w(github github_run) do
    repo =
      case {anchor["owner"], anchor["repo"]} do
        {o, r} when is_binary(o) and is_binary(r) and o != "" and r != "" ->
          "#{o}/#{r}"

        _ ->
          case anchor["key"] do
            key when is_binary(key) ->
              prefix = type <> ":"

              if String.starts_with?(key, prefix) do
                rest = String.replace_prefix(key, prefix, "")

                case String.split(rest, "/") do
                  [o, r | _] when o != "" and r != "" -> "#{o}/#{r}"
                  _ -> nil
                end
              end

            _ ->
              nil
          end
      end

    if is_binary(repo) do
      key = "github_repo:" <> String.downcase(repo)
      if valid_key?(key), do: key
    end
  end

  def key_from_anchor(%{"type" => type} = anchor) when type in ~w(notion drive) do
    cond do
      is_binary(anchor["site_host"]) ->
        normalize_site_host_key(anchor["site_host"])

      is_binary(anchor["url"]) ->
        key_from_url(anchor["url"])

      type == "notion" ->
        "site_host:notion.so"

      type == "drive" ->
        "site_host:docs.google.com"
    end
  end

  def key_from_anchor(%{"type" => "desktop_note", "site_host" => host}) when is_binary(host),
    do: normalize_site_host_key(host)

  def key_from_anchor(%{"url" => url}) when is_binary(url), do: key_from_url(url)
  def key_from_anchor(_), do: nil

  @doc """
  Returns all canonical scope keys governing `anchor`.
  Bare Google Drive anchors match both `site_host:docs.google.com` and `site_host:drive.google.com`.
  Desktop note anchors carrying a normalized `site_host` match both the exact host and its parent doc domain (e.g. `acme.feishu.cn` and `feishu.cn`).
  """
  @spec keys_from_anchor(term()) :: [String.t()]
  def keys_from_anchor(%{"type" => "drive"} = anchor) do
    cond do
      is_binary(anchor["site_host"]) ->
        anchor["site_host"] |> normalize_site_host_key() |> List.wrap()

      is_binary(anchor["url"]) ->
        anchor["url"] |> key_from_url() |> List.wrap()

      true ->
        ["site_host:docs.google.com", "site_host:drive.google.com"]
    end
  end

  def keys_from_anchor(%{"type" => "desktop_note", "site_host" => host}) when is_binary(host) do
    case normalize_site_host_key(host) do
      "site_host:" <> clean = exact ->
        case parent_site_host(clean) do
          parent when is_binary(parent) -> [exact, "site_host:" <> parent]
          nil -> [exact]
        end

      _ ->
        []
    end
  end

  def keys_from_anchor(anchor), do: anchor |> key_from_anchor() |> List.wrap()

  defp parent_site_host(clean) do
    cond do
      String.ends_with?(clean, ".feishu.cn") -> "feishu.cn"
      String.ends_with?(clean, ".larksuite.com") -> "larksuite.com"
      String.ends_with?(clean, ".notion.so") -> "notion.so"
      true -> nil
    end
  end

  defp normalize_site_host_key(host) when is_binary(host) do
    clean =
      host
      |> String.trim()
      |> String.downcase()
      |> String.replace_prefix("www.", "")

    if Regex.match?(@site_host_re, clean) do
      key = "site_host:" <> clean
      if valid_key?(key), do: key
    end
  end

  defp normalize_site_host_key(_), do: nil

  @doc false
  def clean_label(label) when is_binary(label) do
    if String.valid?(label) do
      clean =
        label
        |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
        |> String.replace(~r/\s+/u, " ")
        |> String.trim()

      cond do
        clean == "" -> nil
        String.length(clean) > 160 -> String.slice(clean, 0, 160)
        true -> clean
      end
    end
  end

  def clean_label(_), do: nil

  defp parse_slack_channel(url) when is_binary(url) do
    uri = URI.parse(url)

    with "https" <- uri.scheme,
         host when is_binary(host) <- uri.host,
         true <- Regex.match?(@slack_host_re, host),
         path when is_binary(path) <- uri.path,
         [_, channel_id] <- Regex.run(@slack_group_channel_re, path) do
      channel_id
    else
      _ -> nil
    end
  end

  defp parse_slack_channel(_), do: nil

  defp human_slack_channel_label(name, channel_id) when is_binary(name) do
    trimmed =
      name
      |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
      |> String.trim()
      |> String.trim_leading("#")
      |> String.trim()

    cond do
      trimmed == "" -> nil
      is_binary(channel_id) and String.upcase(trimmed) == String.upcase(channel_id) -> nil
      Regex.match?(@raw_slack_id_re, trimmed) -> nil
      String.length(trimmed) > 48 -> "#" <> String.slice(trimmed, 0, 48)
      true -> "#" <> trimmed
    end
  end

  defp human_slack_channel_label(_, _), do: nil

  defp entry_facts(entry) when is_map(entry) do
    facts = if is_map(entry["facts"]), do: entry["facts"], else: %{}
    chat_type = entry["chat_type"] || facts["chatType"]
    if is_binary(chat_type), do: %{"chatType" => chat_type}, else: %{}
  end

  defp parse_lark_group_chat(url, %{"chatType" => "group"}) when is_binary(url) do
    uri = URI.parse(String.trim(url))

    with "https" <- uri.scheme,
         nil <- uri.userinfo,
         host when is_binary(host) <- uri.host,
         provider when is_binary(provider) <-
           Map.get(@feishu_lark_chat_url_hosts, String.downcase(host)),
         "/client/chat/open" <- uri.path,
         query when is_binary(query) <- uri.query,
         %{"openChatId" => chat_id} <- URI.decode_query(query),
         true <- is_binary(chat_id) and Regex.match?(@feishu_lark_chat_id_re, chat_id) do
      {provider, chat_id}
    else
      _ -> nil
    end
  end

  defp parse_lark_group_chat(_url, _facts), do: nil

  defp human_lark_chat_label(name, chat_id) when is_binary(name) do
    trimmed =
      name
      |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
      |> String.trim()

    down = String.downcase(trimmed)

    cond do
      trimmed == "" -> nil
      is_binary(chat_id) and String.contains?(down, String.downcase(chat_id)) -> nil
      Regex.match?(@raw_feishu_id_re, trimmed) -> nil
      String.length(trimmed) > 48 -> String.slice(trimmed, 0, 48)
      true -> trimmed
    end
  end

  defp human_lark_chat_label(_, _), do: nil

  defp parse_github_repo(url) when is_binary(url) do
    uri = URI.parse(url)

    with "https" <- uri.scheme,
         host when is_binary(host) <- uri.host,
         true <- String.downcase(host) == "github.com",
         path when is_binary(path) <- uri.path,
         [_, owner, repo] <- Regex.run(@github_repo_re, path) do
      "#{owner}/#{repo}"
    else
      _ -> nil
    end
  end

  defp parse_github_repo(_), do: nil

  defp mail_item?(toolkit, _url) when toolkit in ~w(gmail outlook), do: true

  defp mail_item?(_toolkit, url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) ->
        down = String.downcase(host)
        down == "mail.google.com" or String.starts_with?(down, "outlook.")

      _ ->
        false
    end
  end

  defp mail_item?(_, _), do: false

  defp parse_single_mailbox(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "" ->
        nil

      String.length(raw) >= @sender_display_slice_limit ->
        nil

      String.ends_with?(trimmed, "…") or String.ends_with?(trimmed, "...") ->
        nil

      String.contains?(trimmed, ["<", ">"]) ->
        case Regex.run(@angle_mailbox_re, trimmed) do
          [_, email] -> email
          _ -> nil
        end

      true ->
        case Regex.run(@bare_mailbox_re, trimmed) do
          [_, email] -> email
          _ -> nil
        end
    end
  end

  defp parse_single_mailbox(_), do: nil

  defp first_non_empty(first, second) do
    cond do
      is_binary(first) and String.trim(first) != "" -> first
      is_binary(second) and String.trim(second) != "" -> second
      true -> nil
    end
  end
end
