defmodule BridgeForTeams.OwnerNotifications do
  @moduledoc """
  Emails an Agent Swarm's owners about a problem only they can fix. Salix
  reports the problem through `SalixAgent.Ports.OwnerAlerts`; this module
  records it, and `BridgeForTeams.OwnerNotifications.Worker` sends it from a
  fixed template through `BridgeForTeams.TeamsMail`.

  The owners are every user whose effective role on the swarm is admin: an
  explicit project `"admin"` grant, or an org owner or admin. Agents never
  see the recipients or write the text.

  Kinds (see `SalixAgent.Ports.OwnerAlerts` for their facts):

    * `"model_failing"`: an agent stopped because its model calls kept failing.
    * `"reauthorization_required"`: an OAuth connection must be reconnected.
    * `"external_message_burst"`: chats with outside members sent more than
      group triage evaluates at once. The email has counts only.
    * `"reply_window_closed"`: WeChat takes no reply until the person writes to
      the bot again. The email says nothing of the message that waited.
    * `"inbound_access_widened"`: a change let more people reach the swarm
      through Feishu or Lark (`BridgeForTeams.InboundAccessAudit`). It goes to
      the Organization owners only, names no person, and points to the
      audit list.

  A swarm gets at most one email a UTC day for each kind and subject
  (`dedupe_key`). Alerts for groups that are not a live swarm are ignored.

  An `"external_message_burst"` alert is one batch, and none is lost: the email
  waits 10 minutes and adds up what comes meanwhile. Its day is the one it is
  due on, not the one of the alert. What comes after it was sent is added up in
  the next day's email, which is due at the start of that day whether or not
  another batch follows. An email that would leave on a day that already had
  one (it was due the day before) adds its counts to the next day's too
  (`BridgeForTeams.OwnerNotifications.Worker`).
  """

  import Ecto.Query

  alias BridgeForTeams.{Memberships, Repo}

  alias BridgeForTeams.Schema.{
    Agent,
    Organization,
    OrgMembership,
    OwnerNotification,
    Project,
    ProjectMembership
  }

  @kinds ~w(model_failing reauthorization_required external_message_burst reply_window_closed)
  @fact_keys ~w(agent_id category status quota_exhausted provider alias action
                deferred shed limit window_seconds)
  @burst_gather_seconds 600
  @max_text 120

  @doc "The `SalixAgent.Ports.OwnerAlerts` callback (set at application start)."
  @spec owner_alert(String.t(), String.t(), String.t(), map()) :: :ok
  def owner_alert(group_id, kind, ref, facts)
      when kind in @kinds and is_binary(group_id) and is_binary(ref) and is_map(facts) do
    case live_project(group_id) do
      %Project{} = project -> record(project, kind, ref, facts)
      nil -> :ok
    end
  end

  def owner_alert(_group_id, _kind, _ref, _facts), do: :ok

  @doc """
  Record one notification for `project`, unless one for the same subject exists
  today. `opts` may give the time (`:now`).
  """
  @spec record(Project.t(), String.t(), String.t(), map(), keyword()) :: :ok
  def record(project, kind, ref, facts, opts \\ [])

  def record(%Project{} = project, "external_message_burst" = kind, ref, facts, opts) do
    due = DateTime.add(now(opts), @burst_gather_seconds, :second)
    day = DateTime.to_date(due)
    row = %{project_id: project.id, kind: kind, ref: clip(ref, 255 - 40), facts: counts(facts)}

    if add_counts(row, day, due), do: :ok, else: count_next_day(row, due)
  end

  def record(%Project{} = project, kind, ref, facts, opts) do
    now = now(opts)
    ref = clip(ref, 255 - 40)

    Repo.insert(
      %OwnerNotification{
        project_id: project.id,
        kind: kind,
        ref: ref,
        dedupe_key: "#{kind}:#{ref}:#{Date.to_iso8601(DateTime.to_date(now))}",
        facts: sanitize(facts),
        send_after: now
      },
      on_conflict: :nothing,
      conflict_target: [:project_id, :dedupe_key]
    )

    :ok
  end

  @doc "Adds the counts of the burst email `n`, not sent, to the one of the day after `now`."
  @spec carry_over(OwnerNotification.t(), DateTime.t()) :: :ok
  def carry_over(%OwnerNotification{} = n, now),
    do: count_next_day(Map.take(n, [:project_id, :kind, :ref, :facts]), now)

  defp count_next_day(row, at) do
    day = at |> DateTime.to_date() |> Date.add(1)
    true = add_counts(row, day, DateTime.new!(day, ~T[00:00:00.000000], "Etc/UTC"))
    :ok
  end

  defp now(opts),
    do: Keyword.get_lazy(opts, :now, fn -> SystemsClock.timestamp(:utc_datetime_usec) end)

  defp counts(facts) do
    facts = sanitize(facts)
    Map.merge(facts, %{"deferred" => facts["deferred"] || 0, "shed" => facts["shed"] || 0})
  end

  # Adds the counts to the email of `day`, or starts it. `false` once a worker
  # has taken that email to send (`attempts`): its counts are read.
  defp add_counts(row, day, due) do
    %{"deferred" => deferred, "shed" => shed} = row.facts

    more =
      from(n in OwnerNotification,
        where: n.status == "pending" and n.attempts == 0,
        update: [
          set: [
            facts:
              fragment(
                "? || jsonb_build_object('deferred', (?->>'deferred')::bigint + ?::bigint, 'shed', (?->>'shed')::bigint + ?::bigint)",
                n.facts,
                n.facts,
                ^deferred,
                n.facts,
                ^shed
              )
          ]
        ]
      )

    # A row expires a day after `created_at`, so that counts from when it is due.
    entry =
      Map.merge(row, %{
        id: SystemsRuntime.Proc.uuid(),
        dedupe_key: "#{row.kind}:#{row.ref}:#{Date.to_iso8601(day)}",
        status: "pending",
        attempts: 0,
        send_after: due,
        created_at: due,
        updated_at: due
      })

    {added, _} =
      Repo.insert_all(OwnerNotification, [entry],
        on_conflict: more,
        conflict_target: [:project_id, :dedupe_key]
      )

    added == 1
  end

  @doc """
  The swarm's owner emails: explicit project admins plus the org's owners and
  admins, without blanks or case duplicates. A `"cxo"` or `"privacy"` swarm's
  are the org owners' alone.
  """
  @spec owner_emails(Project.t()) :: [String.t()]
  def owner_emails(%Project{} = project), do: owner_emails(project, nil)

  @doc """
  The recipients of a notification of `kind`: `owner_emails/1`, except that a
  widened inbound access goes to the Organization owners alone, so the admin
  who made the change is not the only one told.
  """
  @spec owner_emails(Project.t(), String.t() | nil) :: [String.t()]
  def owner_emails(%Project{} = project, "inbound_access_widened"),
    do: emails(Repo.all(org_emails(project, ["owner"])))

  def owner_emails(%Project{} = project, _kind) do
    if Memberships.restricted_kind?(project.kind) do
      emails(Repo.all(org_emails(project, ["owner"])))
    else
      explicit =
        from(m in ProjectMembership,
          join: u in assoc(m, :user),
          where: m.project_id == ^project.id and m.role == "admin",
          select: u.email
        )

      emails(Repo.all(explicit) ++ Repo.all(org_emails(project, ["owner", "admin"])))
    end
  end

  defp org_emails(%Project{} = project, roles) do
    from(m in OrgMembership,
      join: u in assoc(m, :user),
      where: m.org_id == ^project.org_id and m.role in ^roles,
      select: u.email
    )
  end

  defp emails(emails) do
    emails
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq_by(&String.downcase/1)
    |> Enum.sort()
  end

  @doc """
  The email for a notification: `{subject, body}`, in the org's default
  language (`en` or `zh_Hans`). `base_url` is the dashboard's public URL.
  """
  @spec render(OwnerNotification.t(), Project.t(), Organization.t(), String.t() | nil) ::
          {String.t(), String.t()}
  def render(%OwnerNotification{} = n, %Project{} = project, %Organization{} = org, base_url) do
    locale = if org.default_locale == "zh_Hans", do: :zh, else: :en
    template(n.kind, locale, n.facts, project, org, link(n.kind, n.facts, project, org, base_url))
  end

  defp template("model_failing", :en, facts, project, org, url) do
    {"[Action needed] #{project.name}: an agent's model keeps failing",
     """
     An agent in the Agent Swarm "#{project.name}" (#{org.name}) has stopped working: its model calls kept failing.

     Agent: #{agent_label(facts["agent_id"], :en)}
     Reason: #{model_reason(facts, :en)}

     Check the swarm's model settings and provider account#{link_line(url, :en)}

     The agent resumes on its next message. You get at most one such email a day for this agent.
     """}
  end

  defp template("model_failing", :zh, facts, project, org, url) do
    {"【需处理】#{project.name}：agent 的模型调用持续失败",
     """
     Agent Swarm「#{project.name}」（#{org.name}）中的一个 agent 已停止工作：模型调用连续失败。

     Agent：#{agent_label(facts["agent_id"], :zh)}
     原因：#{model_reason(facts, :zh)}

     请检查这个 swarm 的模型设置和模型服务账号#{link_line(url, :zh)}

     agent 收到下一条消息时会重新尝试。同一个 agent 每天最多收到一封这类邮件。
     """}
  end

  defp template("reauthorization_required", :en, facts, project, org, url) do
    {"[Action needed] #{project.name}: reconnect #{provider_name(facts["provider"])}",
     """
     The #{provider_name(facts["provider"])} connection#{alias_part(facts["alias"], :en)} in the Agent Swarm "#{project.name}" (#{org.name}) can no longer refresh its access, so agents cannot use it.

     Reconnect it#{link_line(url, :en)}

     You get at most one such email a day for this connection.
     """}
  end

  defp template("reauthorization_required", :zh, facts, project, org, url) do
    {"【需处理】#{project.name}：请重新连接 #{provider_name(facts["provider"])}",
     """
     Agent Swarm「#{project.name}」（#{org.name}）中的 #{provider_name(facts["provider"])} 连接#{alias_part(facts["alias"], :zh)}已无法刷新授权，agent 暂时用不了它。

     请重新连接#{link_line(url, :zh)}

     同一个连接每天最多收到一封这类邮件。
     """}
  end

  defp template("external_message_burst", :en, facts, project, org, url) do
    {"[Notice] #{project.name}: many messages from external chats",
     """
     Chats with people outside your organization sent the Agent Swarm "#{project.name}" (#{org.name}) more messages than it checks at once.

     Message batches made to wait: #{facts["deferred"]}
     Message batches not checked at all: #{facts["shed"]}
     Limit: #{facts["limit"]} batches in #{facts["window_seconds"]} seconds

     A batch that waits is checked again about two minutes later. If the limit is still reached then, the Swarm does not check it. Look at your external chats for messages that need a person, and see the swarm#{link_line(url, :en)}

     You get at most one such email a day for this swarm. The counts are of the time since the last one.
     """}
  end

  defp template("external_message_burst", :zh, facts, project, org, url) do
    {"【提醒】#{project.name}：外部群消息激增",
     """
     有组织外成员的群聊在短时间内给 Agent Swarm「#{project.name}」（#{org.name}）发来大量消息，超过了它一次能处理的数量。

     被延后的消息批次：#{facts["deferred"]}
     完全没有检查的消息批次：#{facts["shed"]}
     上限：每 #{facts["window_seconds"]} 秒 #{facts["limit"]} 批

     被延后的批次约两分钟后会再检查一次；如果那时仍超过上限，就不再检查。请到外部群里看看有没有需要人处理的消息，并查看这个 swarm#{link_line(url, :zh)}

     同一个 swarm 每天最多收到一封这类邮件，数量从上一封之后算起。
     """}
  end

  defp template("reply_window_closed", :en, facts, project, org, url) do
    name = provider_name(facts["provider"])

    {"[Notice] #{project.name}: a #{name} reply was not delivered",
     """
     #{name} no longer takes replies from the Agent Swarm "#{project.name}" (#{org.name}) in one chat. A reply was not delivered. It is still in the swarm's inbox.

     The person must send the bot a message in #{name} before it can reply there again. See the swarm#{link_line(url, :en)}
     """}
  end

  defp template("reply_window_closed", :zh, facts, project, org, url) do
    name = provider_name(facts["provider"])

    {"【提醒】#{project.name}：有一条#{name}回复未送达",
     """
     #{name}的一个对话暂时不再接收 Agent Swarm「#{project.name}」（#{org.name}）的回复，有一条回复没有送达，内容仍保留在该 swarm 的收件箱里。

     需要对方先在#{name}里给机器人发一条消息，才能恢复回复。查看这个 swarm#{link_line(url, :zh)}
     """}
  end

  defp template("inbound_access_widened", :en, _facts, project, org, url) do
    {"[Security] #{project.name}: Feishu/Lark access was widened",
     """
     Today, a change in the Agent Swarm "#{project.name}" (#{org.name}) let more people reach it through Feishu or Lark: the inbound whitelist was turned off, a person or department was added, external tenants were allowed, or a whitelist request was approved.

     If you did not expect this, check the audit list (filter: Inbound access)#{link_line(url, :en)}

     You get at most one such email a day for this swarm. Later changes of the same day are in the audit list only.
     """}
  end

  defp template("inbound_access_widened", :zh, _facts, project, org, url) do
    {"【安全提醒】#{project.name}：飞书/Lark 入站访问被放宽",
     """
     今天 Agent Swarm「#{project.name}」（#{org.name}）的飞书/Lark 入站访问被放宽：白名单被关闭、加了人或部门、允许了外部租户，或批准了白名单申请。

     如果这不是你们预期的操作，请查看审计日志（筛选：入站访问）#{link_line(url, :zh)}

     同一个 Swarm 每天最多收到一封这类邮件，当天之后的改动只记在审计日志里。
     """}
  end

  defp model_reason(%{"quota_exhausted" => true}, :en),
    do: "the model provider account has run out of balance or quota."

  defp model_reason(%{"quota_exhausted" => true}, :zh), do: "模型服务账号的余额或额度已用完。"

  defp model_reason(%{"status" => status}, :en) when is_integer(status),
    do: "the model provider kept answering HTTP #{status}."

  defp model_reason(%{"status" => status}, :zh) when is_integer(status),
    do: "模型服务持续返回 HTTP #{status}。"

  defp model_reason(facts, :en),
    do: "the model provider kept returning errors (#{facts["category"] || "unknown"})."

  defp model_reason(facts, :zh), do: "模型服务持续返回错误（#{facts["category"] || "unknown"}）。"

  defp agent_label(agent_id, locale) when is_binary(agent_id) do
    case Repo.one(
           from(a in Agent, where: a.salix_agent_id == ^agent_id, select: a.role, limit: 1)
         ) do
      "router" when locale == :zh -> "Router（主 agent）"
      "router" -> "Router"
      _worker when locale == :zh -> "Worker（#{agent_id}）"
      _worker -> "Worker (#{agent_id})"
    end
  end

  defp agent_label(_agent_id, _locale), do: "-"

  defp alias_part(alias_name, :en) when is_binary(alias_name) and alias_name != "",
    do: " \"#{alias_name}\""

  defp alias_part(alias_name, :zh) when is_binary(alias_name) and alias_name != "",
    do: "「#{alias_name}」"

  defp alias_part(_alias_name, _locale), do: ""

  @provider_names %{
    "google" => "Google",
    "github" => "GitHub",
    "slack" => "Slack",
    "notion" => "Notion",
    "linear" => "Linear",
    "feishu" => "Feishu",
    "lark" => "Lark",
    "microsoft" => "Microsoft",
    "wechat" => "WeChat",
    "x" => "X",
    "remote_mcp" => "MCP"
  }

  defp provider_name(provider) when is_binary(provider),
    do: Map.get(@provider_names, provider, provider)

  defp provider_name(_provider), do: "OAuth"

  defp link_line(nil, :en), do: " in the Comma for Teams dashboard."
  defp link_line(nil, :zh), do: "（在 Comma for Teams 控制台中操作）。"
  defp link_line(url, :en), do: ":\n#{url}"
  defp link_line(url, :zh), do: "：\n#{url}"

  defp link(kind, _facts, project, %Organization{slug: slug}, base_url)
       when is_binary(base_url) and base_url != "" and is_binary(slug) do
    base =
      String.trim_trailing(base_url, "/") <> "/orgs/#{URI.encode(slug, &URI.char_unreserved?/1)}"

    case kind do
      "inbound_access_widened" -> base <> "/operations"
      "reauthorization_required" -> base <> "/projects/#{project.id}/connections"
      _other -> base <> "/projects/#{project.id}/agents"
    end
  end

  defp link(_kind, _facts, _project, _org, _base_url), do: nil

  defp live_project(group_id) do
    Repo.one(
      from(p in Project,
        where: p.salix_group_id == ^group_id and is_nil(p.archived_at),
        limit: 1
      )
    )
  end

  defp sanitize(facts) do
    facts
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.take(@fact_keys)
    |> Map.new(fn
      {key, value} when is_binary(value) -> {key, clip(value, @max_text)}
      {key, value} when is_integer(value) or is_boolean(value) or is_nil(value) -> {key, value}
      {key, _value} -> {key, nil}
    end)
  end

  defp clip(text, max), do: String.slice(text, 0, max)
end
