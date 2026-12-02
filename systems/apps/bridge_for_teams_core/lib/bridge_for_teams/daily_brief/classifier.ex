defmodule BridgeForTeams.DailyBrief.Classifier do
  @moduledoc """
  Deterministic relevance of one message to one member, before any model reads it.

  P0 reasons: the message mentions the member, names one of the member's
  aliases, replies in a thread the member wrote in, or is the member's own.
  P1 reasons: it names one of the member's project terms, or a person wrote
  it in one of the member's main channels. A bot message counts only when it
  mentions or names the member (meeting notes list who attended), replies in
  a thread the member wrote in, or is in a main channel the member reads with
  its bot messages.
  """

  @p0 [:mention, :alias, :thread, :own]
  # A bot's short notice that names someone ("XP deployed") is not theirs to
  # read; meeting notes listing who attended run to thousands of characters.
  @write_up_length 800
  @slack_user_mention_re ~r/<@([UW][A-Z0-9]+)(?:\|[^>]*)?>/
  @broadcast_re ~r/<!(?:channel|here|everyone)(?:\|[^>]*)?>|<at\s+user_id="all">/i
  @profile_stop_words MapSet.new([
                        "a",
                        "an",
                        "and",
                        "any",
                        "all",
                        "are",
                        "as",
                        "at",
                        "be",
                        "by",
                        "do",
                        "for",
                        "from",
                        "if",
                        "in",
                        "is",
                        "it",
                        "my",
                        "no",
                        "of",
                        "on",
                        "or",
                        "so",
                        "that",
                        "the",
                        "this",
                        "to",
                        "up",
                        "us",
                        "we",
                        "with",
                        "team",
                        "lead",
                        "engineer",
                        "engineering",
                        "developer",
                        "manager",
                        "director",
                        "staff",
                        "senior",
                        "principal",
                        "member",
                        "owner",
                        "admin",
                        "work",
                        "task",
                        "tasks",
                        "issue",
                        "issues",
                        "review",
                        "reviews",
                        "update",
                        "updates",
                        "release",
                        "releases",
                        "build",
                        "builds",
                        "deploy",
                        "deploys",
                        "fix",
                        "fixes",
                        "bug",
                        "bugs",
                        "test",
                        "tests",
                        "check",
                        "checks",
                        "report",
                        "reports",
                        "alert",
                        "alerts",
                        "notice",
                        "notices",
                        "message",
                        "messages",
                        "channel",
                        "channels",
                        "group",
                        "groups",
                        "project",
                        "projects",
                        "product",
                        "products",
                        "system",
                        "systems",
                        "service",
                        "services",
                        "app",
                        "apps",
                        "client",
                        "server",
                        "general",
                        "misc",
                        "other",
                        "others",
                        "负责",
                        "负责人",
                        "工程师",
                        "研发",
                        "开发",
                        "同学",
                        "经理",
                        "主管",
                        "团队",
                        "成员",
                        "项目",
                        "产品",
                        "系统",
                        "服务",
                        "应用",
                        "相关",
                        "问题",
                        "处理",
                        "确认",
                        "同步",
                        "更新",
                        "发布",
                        "通知",
                        "告警",
                        "提醒",
                        "消息",
                        "频道",
                        "群聊",
                        "日常",
                        "其他",
                        "客户端",
                        "服务端",
                        "线上",
                        "线下",
                        "测试",
                        "发版",
                        "上线",
                        "配置",
                        "数据",
                        "文档",
                        "需求",
                        "方案",
                        "接口",
                        "页面",
                        "功能",
                        "业务",
                        "平台",
                        "工具",
                        "脚本",
                        "模块",
                        "流程",
                        "工作",
                        "事务",
                        "任务",
                        "事项",
                        "方向",
                        "运维",
                        "运营",
                        "审批",
                        "单据",
                        "排查",
                        "修复",
                        "调整",
                        "升级",
                        "改造",
                        "建设",
                        "集群",
                        "支持",
                        "管理",
                        "维护",
                        "主导",
                        "跟进",
                        "参与",
                        "协助",
                        "测试环境",
                        "生产环境"
                      ])

  @cjk_profile_prefixes ~w(
    不再负责 不需要关注 无需关注 不用管 不负责 不参与 不处理 不跟进 不维护 不管理 不关心 不管 不做
    主要负责 全面负责 非本人 负责 维护 管理 主导 开发 研发 处理 跟进 参与 支持 关注 统筹 推动 协助 非
  )

  @cjk_profile_suffixes ~w(
    相关问题 相关事务 相关工作 相关事项 负责人 工程师 审批流 负责 审批 模块 服务 系统 平台 功能
    业务 流程 工作 事务 任务 问题 事项 相关 方向 团队 研发 开发 维护 排查 修复 调整 升级 改造 建设
    运维 支持 管理 运营 单据 通知 告警 工具 脚本
  )

  @type member :: %{
          user_id: String.t(),
          alias_pattern: Regex.t() | nil,
          project_pattern: Regex.t() | nil,
          profile_pattern: Regex.t() | nil,
          exclusion_pattern: Regex.t() | nil,
          has_role_profile?: boolean(),
          threads: MapSet.t({String.t(), String.t()}),
          channels: %{humans: MapSet.t(String.t()), bots: MapSet.t(String.t())}
        }

  @doc """
  Builds the per-member matcher once per run. `user_id` is the member's id in
  the provider: a Slack user id, or a Feishu or Lark open id.
  """
  @spec member(String.t(), [%{term: String.t(), kind: String.t()}], [map()], map()) :: member()
  def member(user_id, aliases, threads, channels \\ nil) do
    role_and_duty = for %{kind: kind, term: term} <- aliases, kind in ["role", "duty"], do: term
    projects = for %{kind: "project", term: term} <- aliases, do: term
    exclusions = for %{kind: "exclusion", term: term} <- aliases, do: term

    %{
      user_id: user_id,
      alias_pattern:
        pattern(for %{kind: kind, term: term} <- aliases, kind in ["name", "handle"], do: term),
      project_pattern: pattern(projects),
      profile_pattern: pattern(profile_tokens(role_and_duty ++ projects)),
      exclusion_pattern: pattern(profile_tokens(exclusions)),
      has_role_profile?: role_and_duty != [],
      threads: MapSet.new(threads, &{&1.channel_id, &1.thread_ts}),
      channels: channels || %{humans: MapSet.new(), bots: MapSet.new()}
    }
  end

  @spec reasons(map(), member()) :: [atom()]
  def reasons(message, member) do
    text = message.text || ""
    own? = message.actor_id == member.user_id
    bot? = message.actor_kind in ["bot", "app"]

    # Slack writes a mention into the text; Feishu and Lark name it apart.
    mention? =
      String.contains?(text, "<@#{member.user_id}>") or
        member.user_id in List.wrap(message[:mentions])

    cond do
      own? ->
        [:own]

      bot? ->
        [
          {:mention, mention?},
          {:alias,
           String.length(text) >= @write_up_length and matches?(member.alias_pattern, text)},
          {:thread, MapSet.member?(member.threads, {message.channel_id, thread_of(message)})},
          {:channel, MapSet.member?(member.channels.bots, message.channel_id)}
        ]
        |> Enum.filter(&elem(&1, 1))
        |> Enum.map(&elem(&1, 0))

      true ->
        base =
          [
            {:mention, mention?},
            {:alias, matches?(member.alias_pattern, text)},
            {:thread, MapSet.member?(member.threads, {message.channel_id, thread_of(message)})},
            {:project, matches?(member.project_pattern, text)},
            {:channel, MapSet.member?(member.channels.humans, message.channel_id)}
          ]
          |> Enum.filter(&elem(&1, 1))
          |> Enum.map(&elem(&1, 0))

        if base == [] and jev_recall_promoted?(message, member) do
          [:jev_recall]
        else
          base
        end
    end
  end

  @spec tier([atom()]) :: :p0 | :p1 | nil
  def tier(reasons) do
    cond do
      Enum.any?(reasons, &(&1 in @p0)) -> :p0
      :project in reasons or :channel in reasons or :jev_recall in reasons -> :p1
      true -> nil
    end
  end

  defp jev_recall_promoted?(message, member) when is_map(message) do
    text = message[:text] || ""

    with prob_bp when is_integer(prob_bp) <- message[:jev_recall_bp] || message["jev_recall_bp"],
         :promote <-
           SalixStore.ProactiveKernel.gate_jev_decision(%{
             mode: :recall,
             probability_bp: prob_bp
           }),
         false <- mentions_other_user?(message, text, member.user_id),
         false <- matches?(member[:exclusion_pattern], text) do
      if member[:has_role_profile?] do
        matches?(member[:profile_pattern], text) or broadcast_mention?(text)
      else
        true
      end
    else
      _ -> false
    end
  end

  defp mentions_other_user?(message, text, user_id) do
    mentioned_in_text =
      Regex.scan(@slack_user_mention_re, text, capture: :all_but_first)
      |> List.flatten()

    mentioned = Enum.uniq(mentioned_in_text ++ List.wrap(message[:mentions]))
    mentioned != [] and not Enum.member?(mentioned, user_id)
  end

  defp broadcast_mention?(text), do: Regex.match?(@broadcast_re, text)

  defp thread_of(message), do: message.thread_ts || message.ts

  defp matches?(nil, _text), do: false
  defp matches?(pattern, text), do: Regex.match?(pattern, text)

  defp profile_tokens(phrases) do
    phrases
    |> Enum.flat_map(fn phrase ->
      trimmed = String.trim(phrase)

      clauses =
        trimmed
        |> String.split(
          ~r/[\s,，、;；\/|()（）&+]+|(?<=[\p{Han}])(?:以及|还有|或者|和|与|及)(?=[\p{Han}])/u,
          trim: true
        )

      tokens =
        Enum.flat_map(clauses, fn clause ->
          if ascii?(clause) do
            [clause]
          else
            # Split mixed CJK+ASCII tokens (e.g. "iOS证书" -> ["iOS证书", "iOS", "证书"])
            # and strip natural Chinese duty/negation affixes (e.g. "负责支付结算" -> "支付结算",
            # "不负责财务报销" -> "财务报销", "对账服务" -> "对账").
            pieces =
              Regex.scan(
                ~r/[A-Za-z0-9][A-Za-z0-9._+-]*|[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}]{2,}/u,
                clause
              )
              |> List.flatten()
              |> Enum.flat_map(&expand_cjk_affixes/1)

            [clause | pieces]
          end
        end)

      [trimmed | tokens]
    end)
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&distinctive_profile_token?/1)
    |> Enum.uniq_by(&String.downcase/1)
  end

  defp expand_cjk_affixes(token) do
    if ascii?(token) do
      [token]
    else
      stemmed = token |> strip_cjk_prefix() |> strip_cjk_suffix()
      if stemmed != "" and stemmed != token, do: [token, stemmed], else: [token]
    end
  end

  defp strip_cjk_prefix(token) do
    case Enum.find(@cjk_profile_prefixes, &String.starts_with?(token, &1)) do
      nil ->
        token

      prefix ->
        rest = String.replace_prefix(token, prefix, "")
        if String.length(rest) >= 2, do: strip_cjk_prefix(rest), else: token
    end
  end

  defp strip_cjk_suffix(token) do
    case Enum.find(@cjk_profile_suffixes, &String.ends_with?(token, &1)) do
      nil ->
        token

      suffix ->
        rest = String.replace_suffix(token, suffix, "")
        if String.length(rest) >= 2, do: strip_cjk_suffix(rest), else: token
    end
  end

  defp distinctive_profile_token?(token) do
    len = String.length(token)
    down = String.downcase(token)

    len >= 2 and not MapSet.member?(@profile_stop_words, down)
  end

  # ASCII terms match as whole words, so "XP" does not match "export".
  # Multi-character non-ASCII terms (such as 鹏哥) match as substrings;
  # single-character non-ASCII aliases (such as 明) require non-letter
  # boundaries so they do not collide with ordinary words like 明天 or 说明.
  defp pattern(terms) do
    case terms |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq() do
      [] ->
        nil

      terms ->
        source =
          Enum.map_join(terms, "|", fn term ->
            escaped = Regex.escape(term)

            cond do
              ascii?(term) ->
                "(?<![A-Za-z0-9_])" <> escaped <> "(?![A-Za-z0-9_])"

              String.length(term) == 1 ->
                "(?<![\\p{L}\\p{N}_])" <> escaped <> "(?![\\p{L}\\p{N}_])"

              true ->
                escaped
            end
          end)

        Regex.compile!(source, "iu")
    end
  end

  defp ascii?(term), do: term == for(<<c <- term>>, c < 128, into: "", do: <<c>>)
end
