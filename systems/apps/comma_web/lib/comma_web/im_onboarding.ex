defmodule CommaWeb.IMOnboarding do
  @moduledoc """
  Shared Task-first conversational onboarding copy and inline actions for IM
  channels (Telegram and Signal), backed by `Comma.OnboardingTasks`.

  Follows a concise conversational opening with zero forced assistant naming,
  surfacing concrete tasks (preferring discovered computer context when
  available) and naming the exact service each task needs (e.g. Gmail, Google
  Calendar, GitHub) instead of a generic "Connect Google" prompt.
  """

  alias Comma.OnboardingTasks
  alias CommaWeb.{IMGuestIntegration, TelegramCommands}

  @max_button_chars 56

  @doc """
  Builds a conversational Telegram onboarding message and inline keyboard
  buttons for a bound user's workspace.
  """
  @spec telegram_welcome(map(), map(), String.t() | nil, keyword()) ::
          {:ok, String.t(), [map()]} | {:error, term()}
  def telegram_welcome(user, workspace, lang_code, opts \\ [])
      when is_map(user) and is_map(workspace) do
    lang = resolve_lang(lang_code, user)
    include_help_hint? = Keyword.get(opts, :include_help_hint, false)

    with {:ok, payload} <- OnboardingTasks.list_tasks(user, %{}, workspace["id"], locale: lang) do
      tasks = Map.get(payload, "tasks", [])
      text = format_telegram_text(workspace, payload, lang, include_help_hint?)
      buttons = build_telegram_buttons(tasks, lang)
      {:ok, text, buttons}
    end
  end

  @doc """
  Builds a targeted connect prompt when a Telegram user taps an onboarding task
  whose required plugin(s) are not yet installed.
  """
  @spec telegram_connect_prompt(map(), String.t() | nil, map() | nil) :: {String.t(), [map()]}
  def telegram_connect_prompt(task, lang_code, user \\ nil) when is_map(task) do
    lang = resolve_lang(lang_code, user)
    title = task["title"] || ""
    service = missing_service_label(task, lang)

    {text, button_label} =
      if lang == "zh" do
        {"执行「#{title}」需要先在 Comma 中连接 #{service}。连好后重新点一下任务，或者直接发消息给我即可。", "连接 #{service}"}
      else
        {"To run “#{title}”, connect #{service} in Comma first. Once connected, tap the task again or message me here.",
         "Connect #{service}"}
      end

    {text, [%{"text" => button_label, "url" => plugins_url()}]}
  end

  @doc """
  True when `task` requires at least one plugin that is not yet installed.
  """
  @spec needs_plugin?(map()) :: boolean()
  def needs_plugin?(task) when is_map(task) do
    missing_plugins(task) != []
  end

  def needs_plugin?(_task), do: false

  @doc """
  Builds a conversational Signal welcome message for a newly bound workspace.
  Starts with a localized connection confirmation.
  """
  @spec signal_welcome(map(), map(), String.t() | nil) :: String.t()
  def signal_welcome(user, workspace, lang_code \\ nil)
      when is_map(user) and is_map(workspace) do
    lang = resolve_lang(lang_code, user)

    case OnboardingTasks.list_tasks(user, %{}, workspace["id"], locale: lang) do
      {:ok, %{"tasks" => tasks} = payload} when tasks != [] ->
        format_signal_text(workspace, payload, lang)

      _other ->
        default_signal_welcome(lang)
    end
  end

  @doc "Fallback Signal welcome when workspace onboarding tasks cannot be loaded."
  @spec default_signal_welcome() :: String.t()
  def default_signal_welcome, do: default_signal_welcome("en")

  def default_signal_welcome(lang) do
    if Comma.Locale.zh?(lang) do
      "Signal 已连接到 Comma。告诉我你在忙什么吧，我可以帮你整理收件箱、准备会议，或在后台处理任务。"
    else
      "Signal is connected to Comma. Tell me what's on your plate — I can help triage your inbox, prep upcoming meetings, or run tasks in the background."
    end
  end

  def plugins_url do
    IMGuestIntegration.web_origin() <> "/#/plugins"
  end

  # ---- formatting ----

  defp format_telegram_text(workspace, payload, lang, include_help_hint?) do
    tasks = Map.get(payload, "tasks", [])
    source = payload["source"]
    device = payload["device_name"]
    workspace_name = workspace["name"] || "Comma"

    intro =
      cond do
        source == "computer" and is_binary(device) and device != "" and lang == "zh" ->
          "很高兴认识你，我们可以先从你在 #{device} 上最近在忙的几件事开始："

        source == "computer" and is_binary(device) and device != "" ->
          "Nice to meet you — we can start with a few things from #{device}:"

        lang == "zh" ->
          "嗨，我是 Comma，你在「#{workspace_name}」的助手。我可以帮你在后台跟进工作、整理邮件和日程。"

        true ->
          "Hey, I'm Comma — your assistant in “#{workspace_name}”. I can take on tasks in the background and keep you ahead of your work."
      end

    task_lines = Enum.map_join(tasks, "\n", &format_task_bullet(&1, lang))

    footer =
      if lang == "zh" do
        "点下面任一任务直接开始，或者直接告诉我你想处理什么。" <>
          if(include_help_hint?, do: "\n\n随时发送 /help 查看全部命令。", else: "")
      else
        "Tap a task below to get started, or tell me what's on your plate." <>
          if(include_help_hint?, do: "\n\nSend /help anytime for commands.", else: "")
      end

    [intro, task_lines, footer]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  defp format_signal_text(workspace, payload, lang) do
    tasks = Map.get(payload, "tasks", [])
    source = payload["source"]
    device = payload["device_name"]
    workspace_name = workspace["name"] || "Comma"
    needs_connect? = Enum.any?(tasks, &needs_plugin?/1)

    header =
      cond do
        source == "computer" and is_binary(device) and device != "" and lang == "zh" ->
          "Signal 已连接到 Comma。\n\n很高兴认识你，我们可以先从你在 #{device} 上最近在忙的几件事开始："

        source == "computer" and is_binary(device) and device != "" ->
          "Signal is connected to Comma.\n\nNice to meet you — we can start with a few things from #{device}:"

        lang == "zh" ->
          "Signal 已连接到 Comma。\n\n我是你在「#{workspace_name}」的助手。你可以直接发消息让我帮你处理下面这些事："

        true ->
          "Signal is connected to Comma.\n\nI'm your assistant in “#{workspace_name}”. Here are a few things we can start on right away:"
      end

    task_lines =
      tasks
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {task, idx} ->
        "#{idx}. #{task["title"]} (#{task_badge(task, lang)})"
      end)

    connect_line =
      if needs_connect? do
        if lang == "zh" do
          "连接邮箱与应用：#{plugins_url()}"
        else
          "Connect your apps in Comma: #{plugins_url()}"
        end
      else
        ""
      end

    closing =
      if lang == "zh" do
        "直接回复你想做的事就行，不用额外配置。"
      else
        "Just reply with what you'd like me to handle."
      end

    [header, task_lines, connect_line, closing]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  @doc """
  Encodes a task id into Telegram's 64-byte `callback_data` budget without ever
  dropping long or non-ASCII task ids.
  """
  @spec callback_data_for_task(String.t()) :: String.t()
  def callback_data_for_task(task_id) when is_binary(task_id) do
    direct = "ob:" <> task_id

    if byte_size(direct) <= 64 do
      direct
    else
      digest =
        :crypto.hash(:sha256, task_id)
        |> binary_part(0, 12)
        |> Base.encode16(case: :lower)

      "ob:h:" <> digest
    end
  end

  @doc """
  Matches a callback payload (after stripping `"ob:"`) against the current task list,
  supporting both direct ids and `h:<hash>` short tokens.
  """
  @spec match_callback_task([map()], String.t()) :: map() | nil
  def match_callback_task(tasks, key) when is_list(tasks) and is_binary(key) do
    Enum.find(tasks, fn task ->
      id = task["id"]
      is_binary(id) and (id == key or callback_data_for_task(id) == "ob:" <> key)
    end)
  end

  defp build_telegram_buttons(tasks, lang) do
    task_buttons =
      tasks
      |> Enum.filter(&is_binary(&1["id"]))
      |> Enum.map(fn task ->
        label = task_button_label(task, lang)
        %{"text" => label, "callback_data" => callback_data_for_task(task["id"])}
      end)

    if Enum.any?(tasks, &needs_plugin?/1) do
      connect_label = if lang == "zh", do: "在 Comma 中连接应用", else: "Connect apps in Comma"
      task_buttons ++ [%{"text" => connect_label, "url" => plugins_url()}]
    else
      task_buttons
    end
  end

  defp task_button_label(task, lang) do
    title = task["title"] || ""

    suffix =
      if needs_plugin?(task) do
        " · #{missing_service_label(task, lang)}"
      else
        ""
      end

    full = title <> suffix

    if String.length(full) > @max_button_chars do
      String.slice(full, 0, @max_button_chars - 1) <> "…"
    else
      full
    end
  end

  defp format_task_bullet(task, lang) do
    "• #{task["title"]} (#{task_badge(task, lang)})"
  end

  defp task_badge(task, lang) do
    plugins = required_plugins(task)
    missing = missing_plugins(task)

    cond do
      plugins == [] ->
        if lang == "zh", do: "无需连接应用", else: "No app needed"

      missing == [] ->
        label = join_labels(plugins, lang)
        if lang == "zh", do: "#{label} · 已就绪", else: "#{label} · Ready"

      true ->
        label = join_labels(missing, lang)
        if lang == "zh", do: "需要连接 #{label}", else: "Requires #{label}"
    end
  end

  defp required_plugins(task) do
    case task["required_plugins"] do
      list when is_list(list) -> Enum.filter(list, &is_map/1)
      _ -> []
    end
  end

  defp missing_plugins(task) do
    task
    |> required_plugins()
    |> Enum.reject(&(&1["installed"] == true))
  end

  defp missing_service_label(task, lang) do
    case missing_plugins(task) do
      [] -> join_labels(required_plugins(task), lang)
      missing -> join_labels(missing, lang)
    end
  end

  defp join_labels(plugins, lang) do
    labels =
      plugins
      |> Enum.map(&(&1["name"] || &1["label"]))
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    case labels do
      [] -> if lang == "zh", do: "应用", else: "App"
      list -> Enum.join(list, " & ")
    end
  end

  @doc false
  def resolve_lang(lang_code, user) do
    cond do
      is_binary(lang_code) and String.trim(lang_code) != "" ->
        TelegramCommands.language(lang_code)

      is_map(user) and is_binary(user["locale"]) and String.trim(user["locale"]) != "" ->
        TelegramCommands.language(user["locale"])

      true ->
        "en"
    end
  end
end
