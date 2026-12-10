defmodule CommaWeb.ProactiveExecution do
  @moduledoc """
  Zero-cost, read-only execution target resolver attached at proactive handoff.

  When `CommaWeb.ProactiveCheck` routes an `interrupt`, `ask`, or `signal`
  matter into Home, `resolve/5` inspects only local indexed state (zero network
  calls, zero LLM calls) to ground concrete next-step execution targets:

  - GitHub repository / pull request parsed from verified URLs in the item or
    its `linked` GitHub evidence (`runs_on: %{"kind" => "sandbox"}, repo: ...`)
  - Currently connected `still.fail` stations from `SalixEnv.StillfailDevices`
    (`runs_on: %{"kind" => "station", "device_id" => ...}`)
  - Actionability gating (`actionable: false` for read-only FYIs/praise; `nil`
    for login/OTP verification codes) so the Home Router attaches a native
    one-tap `ConversationQuestion` card only when a real next step exists,
    while preserving the `proactive_handoff` delegation invariant (the owner's
    click supplies `source_message_id`).
  """

  alias CommaWeb.MemberPortrait

  @max_connected_stations 3
  @max_suggestions 3
  @empty_costs MapSet.new(["", "none", "n/a", "na", "null", "nil", "无", "没有", "暂无", "-"])

  @non_repo_github_owners ~w(
    about account apps collections contact customer-stories enterprise explore
    features issues login marketplace notifications orgs pricing pulls search
    security sessions settings signup site sponsors topics trending users
  )

  @github_ident_re ~r/^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$/
  @doc """
  Resolves bounded local execution targets for a routed proactive matter.
  Returns `nil` for verification codes, non-actionable FYIs, or when no
  grounded target applies.
  """
  def resolve(workspace, group_id, owner_user_id, item, evidence \\ %{})
      when is_binary(group_id) and is_binary(owner_user_id) and is_map(item) and is_map(evidence) do
    if not actionable?(item) do
      nil
    else
      portrait_repos =
        if is_map(workspace) do
          workspace
          |> MemberPortrait.statements()
          |> MemberPortrait.targets()
          |> Map.get("repos", [])
        else
          []
        end

      env = %{
        stations: list_stillfail_stations(group_id),
        portrait_repos: portrait_repos
      }

      build(item, evidence, env)
    end
  rescue
    _ -> nil
  end

  @doc """
  Pure execution target builder over explicit `item`, `evidence`, and `env`
  (`:stations`, `:portrait_repos`).
  """
  def build(item, evidence \\ %{}, env \\ %{})
      when is_map(item) and is_map(evidence) and is_map(env) do
    if not actionable?(item) do
      nil
    else
      stations = List.wrap(env[:stations] || env["stations"] || [])
      portrait_repos = List.wrap(env[:portrait_repos] || env["portrait_repos"] || [])

      connected = connected_stations(stations)
      github_repo = extract_github_target(item, evidence, portrait_repos)
      suggestions = build_suggestions(item, github_repo, connected)

      if is_nil(github_repo) and connected == [] and suggestions == [] do
        nil
      else
        %{
          "actionable" => true,
          "github_repo" => github_repo,
          "connected_stations" => connected,
          "suggested_actions" => Enum.take(suggestions, @max_suggestions)
        }
        |> Enum.reject(fn {k, v} -> k != "actionable" and v in [nil, []] end)
        |> Map.new()
      end
    end
  end

  @doc """
  Extracts the primary open GitHub `{owner, name, pull_request?}` target only
  from the canonical item URL, structured GitHub-linked evidence, or URLs
  matching portrait-watched `repo:owner/name` targets (never from speculative
  `research` snippets or arbitrary third-party body links).
  """
  def extract_github_target(item, evidence \\ %{}, portrait_repos \\ [])
      when is_map(item) and is_map(evidence) do
    closed_keys = closed_github_keys(evidence)

    canonical_urls =
      [item["url"]]
      |> Enum.filter(&is_binary/1)
      |> Enum.reject(&closed_github_url?(&1, closed_keys))
      |> Kernel.++(structured_github_urls(evidence["linked"], closed_keys))
      |> Kernel.++(structured_github_urls(evidence["linked_after_screening"], closed_keys))

    watched_set =
      portrait_repos
      |> List.wrap()
      |> Enum.filter(&is_binary/1)
      |> MapSet.new(&String.downcase/1)

    watched_urls =
      if MapSet.size(watched_set) > 0 do
        ([item["excerpt"], get_in(item, ["context", "text"])] ++
           open_linked_entries(evidence["linked"]))
        |> collect_urls()
        |> Enum.reject(&closed_github_url?(&1, closed_keys))
        |> Enum.filter(fn url ->
          case parse_github_url(url) do
            [%{"owner" => o, "name" => n}] ->
              MapSet.member?(watched_set, String.downcase("#{o}/#{n}"))

            _ ->
              false
          end
        end)
      else
        []
      end

    parsed =
      (canonical_urls ++ watched_urls)
      |> Enum.uniq()
      |> Enum.flat_map(&parse_github_url/1)

    Enum.find(parsed, &Map.has_key?(&1, "pull_request")) || List.first(parsed)
  end

  @doc "Whether a routed proactive matter warrants a one-tap execution confirmation card."
  def actionable?(item) when is_map(item) do
    decision = item["decision"]
    role = item["role"] || get_in(item, ["assessment", "role"])
    cost = normalized_cost(get_in(item, ["assessment", "cost"]))
    relationship = item["relationship"]

    cond do
      CommaWeb.ProactiveTrust.untrusted?(item) ->
        false

      code?(item) ->
        false

      decision in ~w(interrupt ask) ->
        true

      decision == "signal" ->
        cond do
          relationship == "upcoming_meeting_prep" -> true
          relationship == "mentions_your_work" or role == "someday" -> false
          true -> role in ~w(act calendar) or cost != ""
        end

      true ->
        false
    end
  end

  defp normalized_cost(value) do
    trimmed = value |> to_string() |> String.trim()
    if MapSet.member?(@empty_costs, String.downcase(trimmed)), do: "", else: trimmed
  end

  defp code?(item), do: get_in(item, ["assessment", "code"]) == true

  defp build_suggestions(item, github_repo, connected_stations) do
    sandbox_opts =
      if is_map(github_repo) do
        kind =
          if Map.has_key?(github_repo, "pull_request"), do: "sandbox_pr", else: "sandbox_repo"

        [
          %{
            "kind" => kind,
            "tool" => "im_api.internal.task.create",
            "runs_on" => %{"kind" => "sandbox"},
            "repo" => github_repo
          }
        ]
      else
        []
      end

    coding_like? =
      is_map(github_repo) or item["toolkit"] in ~w(github linear) or
        item["app"] in ~w(GitHub Linear)

    new_station_opts =
      if connected_stations != [] and coding_like? do
        primary = hd(connected_stations)

        [
          %{
            "kind" => "new_station_task",
            "tool" => "im_api.internal.task.create",
            "runs_on" => %{"kind" => "station", "device_id" => primary["device_id"]},
            "station" => primary["name"]
          }
        ]
      else
        []
      end

    draft_opts =
      if sandbox_opts == [] do
        [
          %{
            "kind" => "draft_task",
            "tool" => "proactive.act",
            "action" => "draft"
          }
        ]
      else
        []
      end

    Enum.take(sandbox_opts ++ new_station_opts ++ draft_opts, @max_suggestions)
  end

  defp connected_stations(stations) do
    stations
    |> Enum.filter(&(field(&1, :connected, "connected") == true))
    |> Enum.flat_map(fn station ->
      device_id = field(station, :id, "id") || field(station, :device_id, "device_id")

      if is_binary(device_id) and device_id != "" do
        ws = field(station, :workspace, "workspace") || %{}

        name =
          field(station, :name, "name") || field(ws, :station, "station") || device_id

        workspace_name = field(ws, :name, "name")

        [
          %{
            "device_id" => device_id,
            "name" => String.slice(to_string(name), 0, 80),
            "workspace" =>
              if(is_binary(workspace_name) and workspace_name != "",
                do: String.slice(workspace_name, 0, 80)
              )
          }
          |> Enum.reject(fn {_k, v} -> is_nil(v) end)
          |> Map.new()
        ]
      else
        []
      end
    end)
    |> Enum.uniq_by(& &1["device_id"])
    |> Enum.take(@max_connected_stations)
  end

  defp structured_github_urls(list, closed_keys) when is_list(list) do
    for %{"kind" => kind, "url" => url} = entry <- list,
        kind in ~w(github_pull_request github_issue github_actions_run),
        is_binary(url),
        not closed_github_entry?(entry),
        not closed_github_url?(url, closed_keys),
        do: url
  end

  defp structured_github_urls(_other, _closed_keys), do: []

  defp open_linked_entries(list) when is_list(list),
    do: Enum.reject(list, &closed_github_entry?/1)

  defp open_linked_entries(_other), do: []

  defp closed_github_keys(evidence) when is_map(evidence) do
    (List.wrap(evidence["linked"]) ++ List.wrap(evidence["linked_after_screening"]))
    |> Enum.reduce(MapSet.new(), fn
      %{"kind" => kind, "url" => url} = entry, acc
      when kind in ~w(github_pull_request github_issue) and is_binary(url) ->
        if closed_github_entry?(entry) do
          Enum.reduce(github_identity_keys(url), acc, &MapSet.put(&2, &1))
        else
          acc
        end

      _, acc ->
        acc
    end)
  end

  defp closed_github_entry?(%{"merged" => true}), do: true

  defp closed_github_entry?(%{"state" => state}) when is_binary(state),
    do: String.downcase(String.trim(state)) != "open"

  defp closed_github_entry?(_entry), do: false

  defp closed_github_url?(url, closed_keys) when is_binary(url) do
    MapSet.size(closed_keys) > 0 and
      Enum.any?(github_identity_keys(url), &MapSet.member?(closed_keys, &1))
  end

  defp closed_github_url?(_url, _closed_keys), do: false

  defp github_identity_keys(url) when is_binary(url) do
    trimmed = String.trim(url)
    normalized = trimmed |> String.trim_trailing("/") |> String.downcase()

    pr_keys =
      case parse_github_url(trimmed) do
        [%{"owner" => o, "name" => n, "pull_request" => pr}] ->
          [{:pr, String.downcase(o), String.downcase(n), pr}]

        _ ->
          []
      end

    [{:url, normalized} | pr_keys]
  end

  defp collect_urls(value) when is_binary(value), do: Comma.ProactiveText.scan_https_urls(value)

  defp collect_urls(value) when is_list(value), do: Enum.flat_map(value, &collect_urls/1)

  defp collect_urls(value) when is_map(value) do
    value
    |> Map.values()
    |> Enum.flat_map(&collect_urls/1)
  end

  defp collect_urls(_value), do: []

  # Strict URI-parsed canonical GitHub URL grammar: requires exact `https://github.com`
  # host with no userinfo and canonical `/owner/repo`, `/owner/repo/pull/:n`, or
  # `/owner/repo/issues/:n` path segments so non-GitHub redirect URLs or malformed
  # suffixes are never parsed as execution targets.
  defp parse_github_url(url) when is_binary(url) do
    trimmed = String.trim(url)

    with %URI{scheme: "https", userinfo: userinfo, host: host, port: port, path: path} <-
           URI.parse(trimmed),
         true <- userinfo in [nil, ""] and port in [nil, 443] and is_binary(host),
         "github.com" <- host |> String.downcase() |> String.trim_trailing("."),
         true <- is_binary(path) and not String.contains?(path, "//"),
         segments <- String.split(path, "/", trim: true),
         {:ok, target} <- parse_github_segments(segments) do
      [target]
    else
      _ -> []
    end
  end

  defp parse_github_url(_url), do: []

  defp parse_github_segments([owner, raw_name]) do
    build_github_target(owner, raw_name, nil)
  end

  defp parse_github_segments([owner, raw_name, "pull", num]) do
    parse_github_pr(owner, raw_name, num)
  end

  defp parse_github_segments([owner, raw_name, "pull", num, sub])
       when sub in ~w(files commits checks) do
    parse_github_pr(owner, raw_name, num)
  end

  defp parse_github_segments([owner, raw_name, "issues", num]) do
    if Regex.match?(~r/^\d+$/, num) do
      build_github_target(owner, raw_name, nil)
    else
      :error
    end
  end

  defp parse_github_segments(_segments), do: :error

  defp parse_github_pr(owner, raw_name, num) do
    if Regex.match?(~r/^\d+$/, num) do
      case Integer.parse(num) do
        {pr, ""} when pr > 0 -> build_github_target(owner, raw_name, pr)
        _ -> :error
      end
    else
      :error
    end
  end

  defp build_github_target(owner, raw_name, pr) do
    name = String.trim_trailing(raw_name, ".git")

    if valid_github_ident?(owner) and valid_github_ident?(name) and
         String.downcase(owner) not in @non_repo_github_owners do
      base = %{"owner" => owner, "name" => name}
      {:ok, if(is_integer(pr), do: Map.put(base, "pull_request", pr), else: base)}
    else
      :error
    end
  end

  defp valid_github_ident?(seg) when is_binary(seg) do
    seg not in [".", ".."] and Regex.match?(@github_ident_re, seg)
  end

  defp list_stillfail_stations(group_id) do
    case SalixEnv.StillfailDevices.list(group_id) do
      {:ok, stations} when is_list(stations) -> stations
      _ -> []
    end
  rescue
    _ -> []
  end

  defp field(map, atom_key, string_key) when is_map(map) do
    case Map.fetch(map, atom_key) do
      {:ok, value} -> value
      :error -> Map.get(map, string_key)
    end
  end
end
