defmodule SalixIM.ProactiveScope do
  @moduledoc """
  Canonical, human-readable scope derivation for proactive reminders so repeated
  owner dismissals can deterministically offer one-tap mute or brief-only rules
  without ever muting 1:1 Slack DMs or exposing raw provider IDs.

  Supported scopes:
    * `slack_channel:<channel_id>` — Slack group/public/private channels (`C*` / `G*`, never `D*` DMs)
    * `github_repo:<owner>/<repo>` — GitHub repositories (lowercase)
    * `mail_sender:<email>` — single untruncated RFC 5322 email sender (`< 160` chars)
  """

  @slack_host_re ~r/^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+slack\.com$/i
  @slack_group_channel_re ~r</archives/([CG][A-Z0-9]{7,31})/p\d+(?:$|[/?#])>
  @raw_slack_id_re ~r/^[CDGWU][A-Z0-9]{7,31}$/
  @github_repo_re ~r/^\/([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+)(?:\/(?:issues|pull|discussions|actions|commit|releases)(?:\/|$)|$)/i
  @angle_mailbox_re ~r/^(?:"(?:[^"\\]|\\.)*"|[^<>,"]*)\s*<([A-Za-z0-9._%+'-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})>\s*$/u
  @bare_mailbox_re ~r/^\s*([A-Za-z0-9._%+'-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})\s*$/
  @valid_key_re ~r/^(?:slack_channel:[CG][A-Z0-9]{7,31}|github_repo:[a-z0-9_.-]+\/[a-z0-9_.-]+|mail_sender:[a-z0-9._%+'-]+@[a-z0-9.-]+\.[a-z]{2,})$/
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

          repo = parse_github_repo(url) ->
            compact(%{"key" => "github_repo:" <> String.downcase(repo), "label" => repo})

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

          repo = parse_github_repo(url) ->
            key = "github_repo:" <> String.downcase(repo)
            if valid_key?(key), do: key

          true ->
            nil
        end
    end
  end

  def key_from_entry(_), do: nil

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
