defmodule SalixIM.LarkSuiteProgressCardView do
  @moduledoc """
  What a Feishu or Lark progress card shows (`SalixIM.LarkSuiteProgressCard`).

  The words come from runtime facts only: the activity phase, the tool name,
  and the public `goal` and `target` that `SalixAgent.ActivityEvent` already
  publishes for Comma clients. A tool identifier is never shown. The card
  uses the Feishu card JSON 2.0 schema with `update_multi`, so one PATCH
  updates it for every chat member. Only text built here carries markup;
  activity text is escaped.
  """

  alias SalixIM.Provider.Util

  @max_steps 3
  @label_chars 80
  @summary_chars 120

  @typedoc "`zh` or `en`."
  @type locale :: String.t()

  @doc """
  The reader's language for one source message: Chinese when the text holds
  a Han character and no kana, else English.
  """
  @spec locale(term()) :: locale()
  def locale(text) when is_binary(text) do
    cond do
      # Japanese writes kana beside its kanji; the card has no Japanese.
      Regex.match?(~r/[\x{3040}-\x{30FF}]/u, text) -> "en"
      Regex.match?(~r/[\x{3400}-\x{9FFF}\x{F900}-\x{FAFF}]/u, text) -> "zh"
      true -> "en"
    end
  end

  def locale(_text), do: "en"

  @doc """
  One displayable step for a public activity frame, or nil. `product` is
  the provider's name in the reader's language.
  """
  @spec step(map(), locale(), String.t()) :: {:thinking | :messaging | :tool, String.t()} | nil
  def step(%{"status" => "running", "phase" => "thinking"}, locale, _product),
    do: {:thinking, text(locale, "思考中", "Thinking")}

  def step(%{"status" => "running", "phase" => "messaging"}, locale, _product),
    do: {:messaging, text(locale, "正在写回复", "Writing a reply")}

  def step(
        %{"status" => "running", "phase" => "execution", "summary_class" => "public"} = activity,
        locale,
        product
      ) do
    tool_name = Util.str(activity["tool_name"])
    goal = Util.str(activity["goal"])
    target = Util.str(activity["target"])

    label =
      cond do
        goal != "" -> goal
        tool_name != "" -> describe_tool(tool_name, locale, product)
        true -> nil
      end

    label =
      cond do
        is_nil(label) -> nil
        target != "" and goal == "" -> label <> text(locale, "：", ": ") <> target
        true -> label
      end

    if label, do: {:tool, bounded(label, @label_chars)}
  end

  def step(_activity, _locale, _product), do: nil

  @doc """
  The card for one view. It is one compact grey line, as the still.fail
  progress card is, with the running step and the last steps under it while
  the Router works:

    * `phase`: `:working`, `:done`, `:error` or `:expired`
    * `elapsed_ms`: time since the Router began the request
    * `current`: the step now running, or nil for none to name
    * `steps`: finished steps, oldest first
    * `step_count`: how many tool steps ran
    * `error`: the reason shown for `:error`
  """
  @spec render(map()) :: map()
  def render(%{phase: phase, locale: locale} = view) do
    elapsed = elapsed(Map.get(view, :elapsed_ms, 0), locale)
    status = status_line(phase, view, elapsed, locale)

    lines =
      case phase do
        :working ->
          [grey(status) | current_line(view)] ++ step_lines(view)

        :error ->
          [color("red", status), escape(bounded(error(view, locale), 300))]

        :expired ->
          [
            grey(status),
            grey(
              text(
                locale,
                "一段时间没有收到进度，这张卡片不再刷新，完成后会直接回复。",
                "No progress came for a while, so this card stopped updating. The reply comes when the work is done."
              )
            )
          ]

        :done ->
          [grey(status)]
      end

    %{
      "schema" => "2.0",
      "config" => %{
        "update_multi" => true,
        "summary" => %{"content" => bounded(status, @summary_chars)}
      },
      "body" => %{
        "elements" => [
          %{"tag" => "markdown", "content" => Enum.join(lines, "\n"), "text_size" => "notation"}
        ]
      }
    }
  end

  defp status_line(:working, view, elapsed, locale) do
    if Map.get(view, :elapsed_ms, 0) < 1_000,
      do: text(locale, "正在处理…", "Working…"),
      else: text(locale, "正在处理 · 已用 ", "Working · ") <> elapsed
  end

  defp status_line(:done, view, elapsed, locale) do
    count = Map.get(view, :step_count, 0)

    base = text(locale, "已完成 · 用时 ", "Done · took ") <> elapsed

    if count > 0,
      do: base <> text(locale, " · 共 #{count} 步", " · #{count} #{plural(count)}"),
      else: base
  end

  defp status_line(:error, _view, elapsed, locale),
    do: text(locale, "未能完成 · 用时 ", "Could not finish · took ") <> elapsed

  defp status_line(:expired, _view, elapsed, locale),
    do: text(locale, "已停止刷新 · 已用 ", "Stopped updating · ") <> elapsed

  # Without a step to name, the status line alone says the Router works.
  defp current_line(view) do
    case Map.get(view, :current) do
      label when is_binary(label) and label != "" -> [escape(label)]
      _none -> []
    end
  end

  defp error(view, locale) do
    case Map.get(view, :error) do
      reason when is_binary(reason) and reason != "" -> reason
      _none -> text(locale, "请稍后再发一次。", "Please send it again later.")
    end
  end

  defp step_lines(view) do
    view
    |> Map.get(:steps, [])
    |> Enum.take(-@max_steps)
    |> Enum.map(&grey("- " <> escape(&1)))
  end

  defp plural(1), do: "step"
  defp plural(_count), do: "steps"

  defp grey(content), do: color("grey", content)
  defp color(name, content), do: "<font color='#{name}'>" <> content <> "</font>"

  @doc false
  @spec elapsed(integer(), locale()) :: String.t()
  def elapsed(ms, locale) when is_integer(ms) do
    seconds = div(max(ms, 0), 1000)
    {hours, rest} = {div(seconds, 3600), rem(seconds, 3600)}
    {minutes, seconds} = {div(rest, 60), rem(rest, 60)}

    case locale do
      "zh" ->
        cond do
          hours > 0 -> "#{hours}小时#{minutes}分"
          minutes > 0 -> "#{minutes}分#{seconds}秒"
          true -> "#{seconds}秒"
        end

      _en ->
        cond do
          hours > 0 -> "#{hours}h #{minutes}m"
          minutes > 0 -> "#{minutes}m #{seconds}s"
          true -> "#{seconds}s"
        end
    end
  end

  def elapsed(_ms, locale), do: elapsed(0, locale)

  # An unmapped tool reads as generic work in the reader's language, never as
  # its identifier. A provider tool may come with or without its `im_api.`
  # prefix (a Router's or a CMFT machine's call).
  defp describe_tool(name, locale, product) do
    case String.replace_prefix(name, "im_api.", "") do
      "env.exec" -> text(locale, "执行命令", "Running a command")
      "env.copy" -> text(locale, "复制文件", "Copying files")
      "fs.read_file" -> text(locale, "读取文件", "Reading a file")
      "fs.list_files" -> text(locale, "查找文件", "Looking through files")
      "fs.write_file" -> text(locale, "写入文件", "Writing a file")
      "fs.edit_file" -> text(locale, "编辑文件", "Editing a file")
      "web.search" -> text(locale, "搜索网页", "Searching the web")
      "web.read_pages" -> text(locale, "阅读网页", "Reading web pages")
      "oauth.request_authorization" -> text(locale, "请求授权", "Requesting access")
      "internal.task.create" -> text(locale, "派出任务", "Handing off a task")
      "internal.task." <> _operation -> text(locale, "更新任务", "Updating a task")
      "internal.read_conversation" -> text(locale, "读取对话", "Reading the conversation")
      "task_request." <> _operation -> text(locale, "请其他团队协助", "Asking another team")
      "runtime.delegate" -> text(locale, "分派子任务", "Handing off work")
      "runtime.plan" -> text(locale, "规划步骤", "Planning")
      "memory." <> _operation -> text(locale, "查看记忆", "Checking memory")
      "feishu." <> operation -> provider_tool(operation, locale, product)
      "lark." <> operation -> provider_tool(operation, locale, product)
      "slack." <> operation -> provider_tool(operation, locale, "Slack")
      "task." <> _operation -> text(locale, "安排任务", "Arranging a task")
      _other -> text(locale, "处理中", "Working")
    end
  end

  defp provider_tool(operation, locale, product) do
    cond do
      String.contains?(operation, "search") ->
        text(locale, "在#{product}中搜索", "Searching #{product}")

      String.contains?(operation, ["doc", "drive", "wiki", "sheet", "table", "base", "canvas"]) ->
        text(locale, "查看#{product}文档", "Reading #{product} documents")

      String.contains?(operation, "thread") ->
        text(locale, "读#{product}线程", "Reading a #{product} thread")

      String.contains?(operation, ["message", "chat", "channel", "history"]) ->
        text(locale, "查看#{product}消息", "Reading #{product} messages")

      String.contains?(operation, ["calendar", "meeting", "minutes"]) ->
        text(locale, "查看#{product}日程", "Checking #{product} calendar")

      true ->
        text(locale, "使用#{product}", "Using #{product}")
    end
  end

  defp text("zh", zh, _en), do: zh
  defp text(_locale, _zh, en), do: en

  # Card Markdown escapes angle brackets so activity text cannot inject
  # `<at>` tags, and emphasis markers so it cannot restyle the card.
  defp escape(value) do
    value
    |> String.replace("<", "&#60;")
    |> String.replace(">", "&#62;")
    |> String.replace("*", "\\*")
    |> String.replace("_", "\\_")
    |> String.replace("`", "\\`")
    |> String.replace(~r/[\r\n]+/, " ")
  end

  defp bounded(value, chars) do
    if String.length(value) <= chars,
      do: value,
      else: String.slice(value, 0, chars - 1) <> "…"
  end
end
