defmodule Comma.OnboardingTasks do
  @moduledoc """
  Task-first conversational onboarding backed by optional computer discovery.

  A member's Desktop app may report a strictly bounded, metadata-only snapshot
  of local work clues (installed productivity apps, recently active local Git
  repository names/branches/hosts, and recent non-sensitive Desktop/Downloads
  filenames — never file contents) via `report_computer_context/4`.

  `list_tasks/4` combines any recent snapshot for `(workspace_id, user_id)` with
  the workspace's live plugin catalog to return up to three concrete starter
  Task cards, each naming the specific service(s) required (e.g. GitHub, Slack,
  Gmail, Google Calendar) and whether the underlying plugin is already
  installed. When no computer snapshot exists (such as a mobile-only user), it
  returns a Task-first starter set including a zero-auth instant task.
  """

  alias Comma.{Plugins, Workspaces}
  alias SalixStore.CasRecord

  @max_record_bytes 16_384
  @ttl_seconds 7 * 24 * 3600
  @max_apps 16
  @max_repos 6
  @max_docs 5
  @max_tasks 3

  @allowed_platforms MapSet.new(["macos", "windows", "linux"])
  @known_apps MapSet.new([
                "slack",
                "linear",
                "notion",
                "feishu",
                "lark",
                "figma",
                "cursor",
                "vscode",
                "xcode",
                "mail",
                "mimestream",
                "spark",
                "chrome",
                "arc",
                "zoom",
                "obsidian",
                "github"
              ])

  @sensitive_doc_pattern ~r/(password|passwd|secret|token|credential|apikey|api_key|private|id_rsa|id_ed25519|keychain|wallet|seedphrase|passport|tax|bank|ssn|密码|身份证|密钥|银行卡|(?:^|\.)env(?:\.|$)|\.(pem|key|p12|pfx|kdbx|jks)(?:\.|$))/i

  @doc """
  Stores the member's sanitized desktop discovery snapshot for `workspace_id`.
  Scoped strictly to `(workspace_id, user_id)` in `SalixStore.CasRecord`.
  """
  @spec report_computer_context(map(), map(), String.t(), map()) ::
          {:ok, map()} | {:error, term()}
  def report_computer_context(user, session, workspace_id, attrs)
      when is_map(user) and is_map(session) and is_binary(workspace_id) and is_map(attrs) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id) do
      observed_at = now()

      record = %{
        "user_id" => user["id"],
        "workspace_id" => workspace["id"],
        "device_name" => sanitize_text(attrs["device_name"] || attrs["deviceName"], 80),
        "platform" => sanitize_platform(attrs["platform"]),
        "installed_apps" => sanitize_apps(attrs["installed_apps"] || attrs["installedApps"]),
        "active_repos" => sanitize_repos(attrs["active_repos"] || attrs["activeRepos"]),
        "recent_docs" => sanitize_docs(attrs["recent_docs"] || attrs["recentDocs"]),
        "observed_at" => observed_at,
        "expires_at" => observed_at + @ttl_seconds
      }

      if byte_size(Jason.encode!(record)) > @max_record_bytes do
        {:error, :payload_too_large}
      else
        key = context_key(workspace["id"], user["id"])

        case CasRecord.update(key, fn _current -> record end, attempts: 2) do
          {:ok, _saved} -> {:ok, %{"ok" => true, "observed_at" => observed_at}}
          {:error, reason} -> {:error, reason}
        end
      end
    end
  end

  def report_computer_context(_user, _session, _workspace_id, _attrs),
    do: {:error, :invalid_params}

  @doc """
  Returns up to #{@max_tasks} concrete onboarding Task cards for `workspace_id`,
  preferring clues discovered from the member's computer when available.
  """
  @spec list_tasks(map(), map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_tasks(user, session, workspace_id, opts \\ [])
      when is_map(user) and is_map(session) and is_binary(workspace_id) do
    locale = normalize_locale(Keyword.get(opts, :locale))
    client = Keyword.get(opts, :client)
    now_sec = Keyword.get(opts, :now, now())

    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         {:ok, plugins} <- Plugins.list(user, session, workspace["id"], client: client) do
      unlocked = Enum.reject(plugins, &(&1["locked"] == true))
      context = load_fresh_context(workspace["id"], user["id"], now_sec)
      {source, device_name, observed_at, tasks} = synthesize(context, unlocked, locale)

      {:ok,
       %{
         "source" => source,
         "device_name" => device_name,
         "observed_at" => observed_at,
         "tasks" => tasks
       }}
    end
  end

  # ---- Synthesis ----

  defp synthesize(context, unlocked, locale) when is_map(context) do
    device_name = context["device_name"]
    observed_at = context["observed_at"]
    computer_tasks = build_computer_tasks(context, unlocked, locale)

    if computer_tasks == [] do
      {"starter", nil, nil, build_starter_tasks(unlocked, locale)}
    else
      padded = pad_with_starters(computer_tasks, unlocked, locale)
      {"computer", device_name, observed_at, Enum.take(padded, @max_tasks)}
    end
  end

  defp synthesize(_nil_context, unlocked, locale) do
    {"starter", nil, nil, build_starter_tasks(unlocked, locale)}
  end

  defp build_computer_tasks(context, unlocked, locale) do
    device = context["device_name"]
    tasks = []

    # 1. Most recently active Git repository on the computer
    tasks =
      case List.first(context["active_repos"] || []) do
        %{"name" => repo_name} = repo when is_binary(repo_name) and repo_name != "" ->
          tasks ++ [repo_task(repo, device, unlocked, locale)]

        _ ->
          tasks
      end

    # 2. Installed collaboration apps matching unlocked workspace plugins
    installed_apps = context["installed_apps"] || []
    tasks = tasks ++ app_tasks(installed_apps, device, unlocked, locale)

    # 3. Recent non-sensitive working document on Desktop / Downloads
    tasks =
      case List.first(context["recent_docs"] || []) do
        %{"name" => doc_name} = doc when is_binary(doc_name) and doc_name != "" ->
          tasks ++ [doc_task(doc, device, unlocked, locale)]

        _ ->
          tasks
      end

    tasks
    |> Enum.uniq_by(& &1["id"])
    |> Enum.take(@max_tasks)
  end

  defp repo_task(repo, device, unlocked, locale) do
    name = repo["name"]
    branch = repo["branch"]
    remote_host = repo["remote_host"] || ""

    github =
      if remote_host == "" or String.contains?(remote_host, "github") do
        find_plugin(unlocked, "github")
      else
        nil
      end

    req =
      if github do
        [required_plugin(github, github["name"] || "GitHub", "github")]
      else
        []
      end

    branch_suffix =
      if is_binary(branch) and branch != "" and branch not in ["main", "master"],
        do: " (#{branch})",
        else: ""

    case locale do
      :zh ->
        %{
          "id" => "repo:#{name}",
          "title" => "整理 #{name} 的待处理 PR 与 Issue",
          "reason" => computer_reason_zh(device, "最近活跃项目#{branch_suffix}"),
          "prompt" =>
            "帮我看看 #{name}#{branch_suffix} 最近一周的 PR 和 Issue，把值得创建 Task 跟进的事项都列出来，问我确认要创建哪些。",
          "brand" => if(github, do: "github", else: "comma"),
          "required_plugins" => req
        }

      :en ->
        %{
          "id" => "repo:#{name}",
          "title" => "Review open PRs & issues in #{name}",
          "reason" => computer_reason_en(device, "Recently active#{branch_suffix}"),
          "prompt" =>
            "Take a look at #{name}#{branch_suffix} activity from the past 7 days, list every PR or issue worth turning into a task, and ask which ones I’d like you to create.",
          "brand" => if(github, do: "github", else: "comma"),
          "required_plugins" => req
        }
    end
  end

  defp app_tasks(installed_apps, device, unlocked, locale) do
    app_set = MapSet.new(installed_apps)

    candidates = [
      {"slack", "slack",
       fn plugin ->
         case locale do
           :zh ->
             %{
               "id" => "app:slack",
               "title" => "梳理 Slack 未读消息与待办事项",
               "reason" => computer_reason_zh(device, "常用 Slack"),
               "prompt" => "帮我看看 Slack 最近一周未读的重要讨论和 @我的消息，把值得创建 Task 跟进的事项都列出来，问我确认要创建哪些。",
               "brand" => "slack",
               "required_plugins" => [required_plugin(plugin, "Slack", "slack")]
             }

           :en ->
             %{
               "id" => "app:slack",
               "title" => "Catch up on unread Slack threads",
               "reason" => computer_reason_en(device, "Slack"),
               "prompt" =>
                 "Take a look at my Slack threads and mentions from the past 7 days, list every item worth turning into a task, and ask which ones I’d like you to create.",
               "brand" => "slack",
               "required_plugins" => [required_plugin(plugin, "Slack", "slack")]
             }
         end
       end},
      {"linear", "linear",
       fn plugin ->
         case locale do
           :zh ->
             %{
               "id" => "app:linear",
               "title" => "整理我在 Linear 中待推进的 Issue",
               "reason" => computer_reason_zh(device, "常用 Linear"),
               "prompt" => "帮我看看 Linear 最近一周指派给我或有更新的 Issue，把值得创建 Task 跟进的事项都列出来，问我确认要创建哪些。",
               "brand" => "linear",
               "required_plugins" => [required_plugin(plugin, "Linear", "linear")]
             }

           :en ->
             %{
               "id" => "app:linear",
               "title" => "Prioritize my open Linear issues",
               "reason" => computer_reason_en(device, "Linear"),
               "prompt" =>
                 "Take a look at my Linear issues from the past 7 days, list every item worth turning into a task, and ask which ones I’d like you to create.",
               "brand" => "linear",
               "required_plugins" => [required_plugin(plugin, "Linear", "linear")]
             }
         end
       end},
      {"notion", "notion",
       fn plugin ->
         case locale do
           :zh ->
             %{
               "id" => "app:notion",
               "title" => "汇总近期 Notion 文档更新与待办",
               "reason" => computer_reason_zh(device, "常用 Notion"),
               "prompt" => "帮我看看 Notion 最近一周更新或提及我的页面，把值得创建 Task 跟进的事项都列出来，问我确认要创建哪些。",
               "brand" => "notion",
               "required_plugins" => [required_plugin(plugin, "Notion", "notion")]
             }

           :en ->
             %{
               "id" => "app:notion",
               "title" => "Summarize recent Notion updates",
               "reason" => computer_reason_en(device, "Notion"),
               "prompt" =>
                 "Take a look at my Notion pages and mentions from the past 7 days, list every item worth turning into a task, and ask which ones I’d like you to create.",
               "brand" => "notion",
               "required_plugins" => [required_plugin(plugin, "Notion", "notion")]
             }
         end
       end},
      {"feishu", "feishu",
       fn plugin ->
         case locale do
           :zh ->
             %{
               "id" => "app:feishu",
               "title" => "整理飞书里的未读消息与待办",
               "reason" => computer_reason_zh(device, "常用飞书"),
               "prompt" => "帮我看看飞书最近一周未读的重要消息和待办，把值得创建 Task 跟进的事项都列出来，问我确认要创建哪些。",
               "brand" => "feishu",
               "required_plugins" => [required_plugin(plugin, "飞书", "feishu")]
             }

           :en ->
             %{
               "id" => "app:feishu",
               "title" => "Catch up on unread Feishu messages",
               "reason" => computer_reason_en(device, "Feishu"),
               "prompt" =>
                 "Take a look at my Feishu messages and mentions from the past 7 days, list every item worth turning into a task, and ask which ones I’d like you to create.",
               "brand" => "feishu",
               "required_plugins" => [required_plugin(plugin, "Feishu", "feishu")]
             }
         end
       end},
      {"lark", "lark",
       fn plugin ->
         case locale do
           :zh ->
             %{
               "id" => "app:lark",
               "title" => "整理 Lark 里的未读消息与待办",
               "reason" => computer_reason_zh(device, "常用 Lark"),
               "prompt" => "帮我看看 Lark 最近一周未读的重要消息和待办，把值得创建 Task 跟进的事项都列出来，问我确认要创建哪些。",
               "brand" => "lark",
               "required_plugins" => [required_plugin(plugin, "Lark", "lark")]
             }

           :en ->
             %{
               "id" => "app:lark",
               "title" => "Catch up on unread Lark messages",
               "reason" => computer_reason_en(device, "Lark"),
               "prompt" =>
                 "Take a look at my Lark messages and mentions from the past 7 days, list every item worth turning into a task, and ask which ones I’d like you to create.",
               "brand" => "lark",
               "required_plugins" => [required_plugin(plugin, "Lark", "lark")]
             }
         end
       end}
    ]

    candidates
    |> Enum.flat_map(fn {app_key, plugin_key, builder} ->
      if MapSet.member?(app_set, app_key) do
        case find_plugin(unlocked, plugin_key) do
          nil -> []
          plugin -> [builder.(plugin)]
        end
      else
        []
      end
    end)
    |> Enum.take(2)
  end

  defp doc_task(doc, device, _unlocked, locale) do
    name = doc["name"]

    case locale do
      :zh ->
        %{
          "id" => "doc:#{name}",
          "title" => "从 #{name} 提炼重点与待办",
          "reason" => computer_reason_zh(device, "近期桌面/下载文档"),
          "prompt" => "帮我梳理文档「#{name}」的核心重点，把值得创建 Task 跟进的事项都列出来，问我确认要创建哪些。",
          "brand" => "comma",
          "required_plugins" => []
        }

      :en ->
        %{
          "id" => "doc:#{name}",
          "title" => "Extract action items from #{name}",
          "reason" => computer_reason_en(device, "Recent file"),
          "prompt" =>
            "Help me review \"#{name}\", summarize its key points, list every follow-up worth turning into a task, and ask which ones I’d like you to create.",
          "brand" => "comma",
          "required_plugins" => []
        }
    end
  end

  defp build_starter_tasks(unlocked, locale) do
    google = find_google_plugin(unlocked)
    github = find_plugin(unlocked, "github")

    tasks =
      cond do
        google != nil ->
          [
            inbox_starter(google, locale),
            meetings_starter(google, locale)
          ]

        github != nil ->
          [github_starter(github, locale)]

        true ->
          []
      end

    (tasks ++ [news_starter(locale)])
    |> Enum.take(@max_tasks)
  end

  defp pad_with_starters(computer_tasks, unlocked, locale) do
    existing_ids = MapSet.new(computer_tasks, & &1["id"])
    existing_brands = MapSet.new(computer_tasks, & &1["brand"])

    extras =
      build_starter_tasks(unlocked, locale)
      |> Enum.reject(fn t ->
        MapSet.member?(existing_ids, t["id"]) or
          (t["brand"] != "comma" and MapSet.member?(existing_brands, t["brand"]))
      end)

    Enum.take(computer_tasks ++ extras, @max_tasks)
  end

  defp inbox_starter(google, :zh) do
    %{
      "id" => "starter:inbox",
      "title" => "整理重要未读邮件并起草回复",
      "reason" => nil,
      "prompt" => "帮我看看最近一周未读的重要邮件，把值得创建 Task（如起草回复或持续跟进）的事项都列出来，问我确认要创建哪些。",
      "brand" => "gmail",
      "required_plugins" => [required_plugin(google, "Gmail", "gmail")]
    }
  end

  defp inbox_starter(google, :en) do
    %{
      "id" => "starter:inbox",
      "title" => "Triage my inbox & draft replies",
      "reason" => nil,
      "prompt" =>
        "Take a look at my emails from the past 7 days, list every thread worth turning into a task (like drafting replies or follow-ups), and ask which ones I’d like you to create.",
      "brand" => "gmail",
      "required_plugins" => [required_plugin(google, "Gmail", "gmail")]
    }
  end

  defp meetings_starter(google, :zh) do
    %{
      "id" => "starter:meetings",
      "title" => "准备接下来会议的背景资料与议程",
      "reason" => nil,
      "prompt" => "帮我查看最近一周及即将开始的会议，把值得创建会前准备或会后跟进 Task 的事项都列出来，问我确认要创建哪些。",
      "brand" => "googlecalendar",
      "required_plugins" => [required_plugin(google, "Google 日历", "googlecalendar")]
    }
  end

  defp meetings_starter(google, :en) do
    %{
      "id" => "starter:meetings",
      "title" => "Prep me for upcoming meetings",
      "reason" => nil,
      "prompt" =>
        "Check my meetings from the past 7 days and upcoming schedule, list every meeting worth creating a prep or follow-up task for, and ask which ones I’d like you to create.",
      "brand" => "googlecalendar",
      "required_plugins" => [required_plugin(google, "Google Calendar", "googlecalendar")]
    }
  end

  defp github_starter(github, :zh) do
    %{
      "id" => "starter:github",
      "title" => "整理我名下待处理的 PR 和 Issue",
      "reason" => nil,
      "prompt" => "帮我看看 GitHub 最近一周待处理的 PR 和指派给我的 Issue，把值得创建 Task 跟进的事项都列出来，问我确认要创建哪些。",
      "brand" => "github",
      "required_plugins" => [required_plugin(github, github["name"] || "GitHub", "github")]
    }
  end

  defp github_starter(github, :en) do
    %{
      "id" => "starter:github",
      "title" => "Review my open PRs & issues",
      "reason" => nil,
      "prompt" =>
        "Take a look at my GitHub pull requests and issues from the past 7 days, list every item worth turning into a task, and ask which ones I’d like you to create.",
      "brand" => "github",
      "required_plugins" => [required_plugin(github, github["name"] || "GitHub", "github")]
    }
  end

  defp news_starter(:zh) do
    %{
      "id" => "starter:news",
      "title" => "整理今天最值得关注的科技与 AI 动态",
      "reason" => nil,
      "prompt" => "帮我整理今天最值得关注的科技与 AI 动态，挑真正重要的讲，再问我是否要创建一个按我关注方向定制的每日简报 Task。",
      "brand" => "comma",
      "required_plugins" => []
    }
  end

  defp news_starter(:en) do
    %{
      "id" => "starter:news",
      "title" => "Brief me on today’s top tech news",
      "reason" => nil,
      "prompt" =>
        "Brief me on today’s most important tech and AI news, then ask if I’d like you to create a recurring daily briefing task tailored to the topics I care about.",
      "brand" => "comma",
      "required_plugins" => []
    }
  end

  # ---- Helpers ----

  defp required_plugin(plugin, display_name, brand) do
    %{
      "id" => plugin["id"],
      "name" => display_name,
      "brand" => brand,
      "installed" => plugin["installed"] == true
    }
  end

  defp find_google_plugin(plugins) do
    Enum.find(plugins, fn p ->
      id = String.downcase(to_string(p["id"] || ""))
      brand = String.downcase(to_string(p["brand"] || ""))

      id in ["google", "google-workspace"] or
        brand in ["google", "google-workspace", "googleworkspace"]
    end)
  end

  defp find_plugin(plugins, key) do
    target = String.downcase(key)

    Enum.find(plugins, fn p ->
      id = String.downcase(to_string(p["id"] || ""))
      brand = String.downcase(to_string(p["brand"] || ""))
      id == target or brand == target
    end)
  end

  defp computer_reason_en(device, prefix) when is_binary(device) and device != "",
    do: "#{prefix} on #{device}"

  defp computer_reason_en(_device, prefix), do: "#{prefix} on your computer"

  defp computer_reason_zh(device, prefix) when is_binary(device) and device != "",
    do: "#{prefix}（#{device}）"

  defp computer_reason_zh(_device, prefix), do: "#{prefix}（电脑端）"

  defp load_fresh_context(workspace_id, user_id, now_sec) do
    case CasRecord.get_bounded(context_key(workspace_id, user_id), @max_record_bytes) do
      {:ok, record, _size} when is_map(record) ->
        if record["workspace_id"] == workspace_id and
             record["user_id"] == user_id and
             is_integer(record["expires_at"]) and
             record["expires_at"] > now_sec do
          record
        else
          nil
        end

      _ ->
        nil
    end
  end

  defp context_key(workspace_id, user_id),
    do: "comma/onboarding/computer_context/#{workspace_id}/#{user_id}.json"

  defp normalize_locale(locale) when is_binary(locale) do
    if String.starts_with?(String.downcase(String.trim(locale)), "zh"), do: :zh, else: :en
  end

  defp normalize_locale(_), do: :en

  defp sanitize_platform(platform) when is_binary(platform) do
    down = String.downcase(String.trim(platform))
    if MapSet.member?(@allowed_platforms, down), do: down, else: nil
  end

  defp sanitize_platform(_), do: nil

  defp sanitize_apps(apps) when is_list(apps) do
    apps
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.downcase(String.trim(&1)))
    |> Enum.filter(&MapSet.member?(@known_apps, &1))
    |> Enum.uniq()
    |> Enum.take(@max_apps)
  end

  defp sanitize_apps(_), do: []

  defp sanitize_repos(repos) when is_list(repos) do
    repos
    |> Enum.filter(&is_map/1)
    |> Enum.flat_map(fn r ->
      name = sanitize_text(r["name"], 80)

      if name do
        [
          %{
            "name" => name,
            "branch" => sanitize_text(r["branch"], 80),
            "remote_host" => sanitize_host(r["remote_host"] || r["remoteHost"]),
            "updated_at" => sanitize_timestamp(r["updated_at"] || r["updatedAt"])
          }
        ]
      else
        []
      end
    end)
    |> Enum.uniq_by(& &1["name"])
    |> Enum.sort_by(&(&1["updated_at"] || 0), :desc)
    |> Enum.take(@max_repos)
  end

  defp sanitize_repos(_), do: []

  defp sanitize_docs(docs) when is_list(docs) do
    docs
    |> Enum.filter(&is_map/1)
    |> Enum.flat_map(fn d ->
      name = sanitize_text(d["name"], 100)

      if name && not Regex.match?(@sensitive_doc_pattern, name) do
        [
          %{
            "name" => name,
            "ext" => sanitize_text(d["ext"], 12),
            "updated_at" => sanitize_timestamp(d["updated_at"] || d["updatedAt"])
          }
        ]
      else
        []
      end
    end)
    |> Enum.uniq_by(& &1["name"])
    |> Enum.sort_by(&(&1["updated_at"] || 0), :desc)
    |> Enum.take(@max_docs)
  end

  defp sanitize_docs(_), do: []

  defp sanitize_text(value, max_len) when is_binary(value) do
    cleaned =
      value
      |> String.replace(~r/[\r\n\t\x00-\x1f]/, " ")
      |> String.trim()

    if cleaned == "" do
      nil
    else
      String.slice(cleaned, 0, max_len)
    end
  end

  defp sanitize_text(_, _), do: nil

  defp sanitize_host(host) when is_binary(host) do
    cleaned =
      host
      |> String.trim()
      |> String.downcase()
      |> String.replace(~r/^[^@]+@/, "")

    if Regex.match?(~r/^[a-z0-9.-]{1,120}$/, cleaned), do: cleaned, else: nil
  end

  defp sanitize_host(_), do: nil

  defp sanitize_timestamp(ts) when is_integer(ts) and ts > 0, do: ts
  defp sanitize_timestamp(_), do: nil

  defp now, do: SystemsClock.system_time(:second)
end
