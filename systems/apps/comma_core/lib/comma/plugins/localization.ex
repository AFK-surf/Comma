defmodule Comma.Plugins.Localization do
  @moduledoc false

  @zh %{
    "x-twitter" => {"浏览公开动态和趋势", "使用应用访问令牌查看 X 上的公开帖子、用户资料、新闻和热门趋势。"},
    "feishu" => {"收发飞书消息", "通过飞书收发工作区消息，并将消息转给对应的机器人。"},
    "lark" => {"收发 Lark 消息", "通过 Lark 收发工作区消息，并将消息转给对应的机器人。"},
    "mac-apps" => {"使用 Mac 上的应用", "在自己的 Mac 上使用日历、提醒事项、通讯录、信息、邮件、备忘录、音乐和地图，也可以调整系统设置、识别图像。"},
    "blender" => {"编辑和渲染场景", "在这台电脑上查看、修改、渲染和导出 Blender 场景。"},
    "github" => {"管理代码仓库和拉取请求", "通过 OAuth 授权或直接调用 API，管理 GitHub 仓库、议题和拉取请求。"},
    "google" =>
      {"搜索邮件、文件、日程和聊天记录",
       "通过 Google 授权，在 Gmail、Google Drive、Google 日历和 Google Chat 中搜索内容（开发者预览版）。"},
    "outlook" => {"连接邮箱和日历", "通过 Composio 连接 Outlook 邮箱和日历。个人例行任务读取数据前，需要账号本人另行授权。"},
    "stillfail" => {"在 Monoid 上运行任务", "通过一台工作站连接 Monoid 工作区，在该工作站上运行 Comma 任务，并查看整个工作区的对话和用量。"},
    "google-colab" => {"在云端使用 GPU", "连接 Google Colab 账号，让智能体使用云端 GPU 运行 PyTorch、CUDA、渲染和机器学习任务。"},
    "app-store-connect" =>
      {"跟踪应用发布、评价和销售情况",
       "每次发布后，Comma 会帮你优化 App Store 页面、跟踪评分和评论，并查看 TestFlight、应用审核、销售和 Xcode Cloud 的情况。在任务中登录即可，无需复制密钥。所有更改都要先经你批准。"},
    "linear" => {"跟踪议题和项目", "通过 Linear 官方 MCP 服务或 API 管理议题和项目。"},
    "notion" => {"管理页面和数据库", "通过 OAuth 授权或直接调用 API，访问和管理 Notion 页面与数据库。"},
    "slack" => {"收发工作区消息", "通过 Slack 即时通信、OAuth 授权或 API 收发工作区消息。"},
    "posthog" => {"分析产品使用情况", "通过 PostHog 官方 MCP 服务分析产品数据、管理功能开关和实验、查看错误。"},
    "stripe" => {"管理付款、客户和账单", "通过 Stripe 官方 MCP 服务处理付款、管理客户和账单。"},
    "dropbox" => {"查找和管理文件", "通过 Composio 查找、读取和管理 Dropbox 文件。"},
    "canva" => {"创建和编辑设计", "通过 Composio 创建、审阅和编辑 Canva 设计。"},
    "hubspot" => {"管理联系人和交易", "通过 Composio 管理 HubSpot 联系人、交易和客户关系记录。"},
    "amap" => {"搜地点、查路线和天气", "通过高德地图搜索地点、将地址转换为坐标、规划路线和查询天气。"},
    "baidu-maps" => {"搜地点、查路线和路况", "通过百度地图搜索地点、将地址转换为坐标、规划路线和查询路况。"},
    "tencent-maps" => {"搜索地点和规划路线", "通过腾讯地图搜索地点、将地址转换为坐标并规划路线。"},
    "didi" => {"估价、叫车和跟踪行程", "通过滴滴出行预估车费、呼叫车辆并查看行程进度。"},
    "luckin" => {"点咖啡，到店自取", "查找瑞幸咖啡门店，选择饮品并下单自取。"},
    "qcc" => {"查询企业信息和风险", "查看企业登记信息、股东信息和风险记录。"},
    "zhipu-search" => {"搜索网页", "通过智谱官方搜索服务查找网页信息。"},
    "gitee" => {"管理代码仓库和合并请求", "通过 Gitee 托管的 MCP 服务管理仓库、议题和合并请求。"},
    "tencent-docs" => {"查看和编辑在线文档", "通过腾讯文档官方 MCP 服务读取和编辑文档。"},
    "flomo" => {"记录和查找笔记", "在 flomo 中写下想法，搜索已有笔记。"},
    "pixso" => {"查看设计文件", "通过 Pixso 官方远程 MCP 服务读取设计文件。"},
    "feishu-project" => {"跟踪飞书项目进度", "使用提问者本人的飞书项目账号查看和更新工作项、视图和评论。"},
    "meegle" => {"管理工作项、视图和评论", "使用提问者本人的 Meegle 账号查看和更新工作项、视图和评论。"},
    "fastmail" => {"管理邮件、联系人和日历", "通过 Fastmail 官方 MCP 服务访问邮件、联系人和日历。"},
    "wecom-msg" => {"以机器人身份收发群消息", "查看企业微信机器人所在的群聊和群消息，并以机器人身份发送消息。"},
    "wecom-mail" => {"搜索和收发邮件", "搜索、阅读和发送企业微信机器人创建者的邮件。"},
    "wecom-doc" => {"创建和编辑在线文档", "在企业微信中创建、搜索、阅读和编辑文档、表格和智能页面。"},
    "wecom-todo" => {"管理待办事项", "在企业微信中创建、查看、更新和完成待办事项。"},
    "wecom-schedule" => {"安排日程和查找空闲时间", "查看、搜索、创建和更新企业微信日程，查找空闲时段。"},
    "wecom-meeting" => {"管理会议和查看转写记录", "查看、搜索、创建和更新企业微信会议，获取会议转写记录。"},
    "wecom-disk" => {"查找和整理微盘文件", "在企业微信微盘中搜索、读取、上传和整理文件。"},
    "wecom-contact" => {"查找企业成员", "在企业微信通讯录中搜索本企业的成员。"}
  }

  @credential_labels %{
    "amap" => {"Web Service Key", "Web 服务 Key"},
    "baidu-maps" => {"Server AK", "服务端 AK"},
    "gitee" => {"Personal Access Token", "私人令牌"},
    "tencent-maps" => {"Web Service Key", "Web 服务 Key"},
    "didi" => {"MCP Key", "MCP 密钥"},
    "luckin" => {"MCP Token", "MCP 令牌"},
    "qcc" => {"API Key", "API 密钥"},
    "zhipu-search" => {"API Key", "API 密钥"},
    "fastmail" => {"Fastmail MCP token", "Fastmail MCP 令牌"},
    "x-twitter" => {"App-only Bearer Token", "应用访问令牌"},
    "stillfail" => {"Line for Monoid", "连接命令"},
    "google-colab" => {"Authorization code", "授权码"}
  }

  def project(plugin, %{"owner_scope" => "system", "plugin_id" => id} = definition, locale) do
    plugin
    |> project_copy(id, locale)
    |> project_category(locale)
    |> Map.update!("credentialSetup", &project_credential_setup(&1, definition, locale))
  end

  def project(plugin, _, _), do: plugin

  def project_credential_setup(
        %{"label" => _} = setup,
        %{"owner_scope" => "system", "plugin_id" => id},
        locale
      ) do
    case credential_labels(id) do
      {en, zh} -> %{setup | "label" => if(Comma.Locale.zh?(locale), do: zh, else: en)}
      nil -> setup
    end
  end

  def project_credential_setup(setup, _, _), do: setup

  defp credential_labels("wecom-" <> _), do: {"API key (or full URL)", "apikey（或整段地址）"}
  defp credential_labels(id), do: @credential_labels[id]

  defp project_category(%{"category" => "中国服务"} = plugin, locale) do
    if Comma.Locale.zh?(locale), do: plugin, else: %{plugin | "category" => "China Services"}
  end

  defp project_category(plugin, _), do: plugin

  defp project_copy(plugin, id, locale) do
    with true <- Comma.Locale.zh?(locale),
         {summary, description} <- @zh[id] do
      name = if id == "mac-apps", do: "Mac 应用", else: plugin["name"]
      %{plugin | "summary" => summary, "description" => description, "name" => name}
    else
      false when id == "wecom-disk" ->
        # The upstream English text includes the Chinese product name in parentheses.
        for field <- ["summary", "description"], reduce: plugin do
          result -> Map.update!(result, field, &String.replace(&1, " (微盘)", ""))
        end

      _ ->
        plugin
    end
  end
end
