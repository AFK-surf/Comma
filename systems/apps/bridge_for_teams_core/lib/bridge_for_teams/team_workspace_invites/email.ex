defmodule BridgeForTeams.TeamWorkspaceInvites.Email do
  @moduledoc """
  The Team Workspace invitation email (`BridgeForTeams.TeamWorkspaceInvites`):
  a subject, a text body and an HTML body in `en` or `zh`.

  The HTML part says only who invited the member, to which team workspace,
  one Join button to `url` (Comma on the web), the address to sign in with,
  and that a stranger's invitation can be ignored. The text part also says
  that the team workspace is separate from the personal one and where the
  invitation is in Comma: the account menu at the bottom left, Switch
  workspace › Invitations. Without a `url` (the deployment has no web origin)
  there is no button and the HTML says where the invitation is too. The layout follows Comma's invitation to a
  Task together (`Comma.EmailDelivery.invitation/1`). Every value is escaped.

  The team workspace shows with its icon when it has one (`icon`): the image
  goes as an inline attachment (`attachments`, Postmark's `ContentID`) that
  the HTML names by `cid:`, since mail clients block `data:` images and the
  icon has no public URL. Without one, it shows its initial on a tile.
  """

  @icon_cid "team-icon"

  # The Join button's colour: the design system's brand fill (`--color-bg-brand-solid`, clients/packages/ui
  # theme.css, light mode). Dark mode keeps it: the dark theme's lighter fill (#3b7cff) gives white text about 3.8:1,
  # under the 4.5:1 normal text needs; this one gives it about 5.3:1.
  @brand "#205bff"

  @type fields :: %{
          org_name: String.t(),
          inviter_name: String.t() | nil,
          inviter_email: String.t() | nil,
          comma_email: String.t(),
          url: String.t() | nil,
          logo_url: String.t() | nil,
          icon: %{content_type: String.t(), base64: String.t()} | nil,
          year: integer()
        }

  @spec render(:en | :zh, fields()) :: %{
          subject: String.t(),
          text: String.t(),
          html: String.t(),
          attachments: [map()]
        }
  def render(locale, fields) do
    copy = copy(locale, fields)

    text =
      [copy.text_title, copy.body, copy.separate]
      |> Kernel.++(
        if fields.url, do: [copy.action <> copy.colon <> fields.url, copy.hint], else: [copy.hint]
      )
      |> Kernel.++([copy.ignore])
      |> Enum.join("\n\n")

    %{
      subject: copy.subject,
      text: text,
      html: html(locale, fields, copy),
      attachments: attachments(fields)
    }
  end

  defp copy(:zh, f) do
    who = inviter(f) || "「#{f.org_name}」的管理员"

    %{
      text_title: "#{inviter_full(f) || who} 邀请你加入「#{f.org_name}」",
      subject: "#{who} 邀请你加入 Comma 上的「#{f.org_name}」团队空间",
      title: "#{who} 邀请你加入「#{f.org_name}」",
      body: "你将以 #{f.comma_email} 加入 Comma 上的团队空间「#{f.org_name}」。",
      invited_by: "邀请人",
      separate: "团队空间和你的个人空间相互隔离：组织只能看到团队空间，看不到你个人空间里的任何内容。",
      card: "团队空间",
      colon: "：",
      action: "加入「#{f.org_name}」",
      hint:
        "打开 Comma 并用 #{f.comma_email} 登录，在左下角账号菜单「切换工作空间 › 邀请」里点「加入 #{f.org_name}」，再点「接受」；也可以在那里拒绝。",
      ignore: "如果你不认识这个组织或邀请人，忽略这封邮件即可：不加入就不会创建任何空间。",
      sign_in: "用 #{f.comma_email} 登录后加入。",
      ignore_short: "不认识邀请人或这个组织？忽略这封邮件即可。",
      preheader: "以 #{f.comma_email} 加入「#{f.org_name}」的团队空间。"
    }
  end

  defp copy(:en, f) do
    who = inviter(f) || "An admin of #{f.org_name}"

    %{
      text_title: "#{inviter_full(f) || who} invited you to join #{f.org_name}",
      subject: "#{who} invited you to join #{f.org_name} on Comma",
      title: "#{who} invited you to join #{f.org_name}",
      body: "You'll join the #{f.org_name} team workspace on Comma as #{f.comma_email}.",
      invited_by: "Invited by",
      separate:
        "It is separate from your personal workspace: the organization sees only the team workspace, never anything in your personal one.",
      card: "Team workspace",
      colon: ": ",
      action: "Join #{f.org_name}",
      hint:
        "Open Comma and sign in as #{f.comma_email}. In the account menu at the bottom left, choose Switch workspace › Invitations › Join #{f.org_name}, then Accept. You can also decline there.",
      ignore:
        "If you do not know this organization or the person who invited you, ignore this email. Nothing is created unless you join.",
      sign_in: "Sign in as #{f.comma_email} to join.",
      ignore_short: "Don't know who invited you? Ignore this email.",
      preheader: "Join the #{f.org_name} team workspace as #{f.comma_email}."
    }
  end

  defp inviter(%{inviter_name: name}) when is_binary(name), do: name
  defp inviter(%{inviter_email: email}) when is_binary(email), do: email
  defp inviter(_fields), do: nil

  # In the text body the inviter's address follows their name.
  defp inviter_full(%{inviter_name: name, inviter_email: email})
       when is_binary(name) and is_binary(email) and name != email,
       do: "#{name} (#{email})"

  defp inviter_full(fields), do: inviter(fields)

  defp html(locale, f, copy) do
    lang = if locale == :zh, do: "zh-Hans", else: "en"
    initial = f.org_name |> String.trim() |> String.first() |> Kernel.||("?") |> String.upcase()

    # The inviter's address beside their name, unless the name is the address.
    inviter_line =
      case {f.inviter_name, f.inviter_email} do
        {nil, nil} ->
          ""

        {name, email} when is_binary(name) and is_binary(email) and name != email ->
          ~s(<span style="font-weight:600">#{escape(name)}</span><span class="muted" style="color:#7a7a7a"> · #{escape(email)}</span>)

        {name, email} ->
          ~s(<span style="font-weight:600">#{escape(name || email)}</span>)
      end

    logo =
      if f.logo_url,
        do:
          ~s(<tr><td style="padding-bottom:24px"><img src="#{escape(f.logo_url)}" alt="Comma" width="40" height="40" style="display:block;border:0;border-radius:10px"></td></tr>),
        else: ""

    button =
      if f.url,
        do:
          ~s(<tr><td style="padding-top:28px"><a class="button" href="#{escape(f.url)}" style="display:inline-block;padding:12px 24px;background-color:#{@brand};color:#ffffff;border-radius:8px;font-size:16px;line-height:20px;font-weight:600;text-decoration:none">#{escape(copy.action)}</a></td></tr>),
        else: ""

    """
    <!DOCTYPE html>
    <html lang="#{lang}" dir="ltr">
    <head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><meta name="x-apple-disable-message-reformatting"><meta name="color-scheme" content="light dark"><meta name="supported-color-schemes" content="light dark"><title>#{escape(copy.title)}</title>
    <style>
      @media (prefers-color-scheme: dark) {
        .page { background-color:#0f0f10 !important; color:#ededed !important; }
        .card { background-color:#18191b !important; border-color:#2a2b2e !important; }
        .muted { color:#9a9a9f !important; }
        .rule { border-color:#2a2b2e !important; }
        .button { background-color:#{@brand} !important; color:#ffffff !important; }
        .avatar { background-color:#ededed !important; color:#141414 !important; }
      }
      @media (max-width: 480px) { .button { display:block !important; text-align:center !important; } }
    </style></head>
    <body class="page" style="margin:0;padding:0;background-color:#ffffff;color:#141414;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI','PingFang SC','Microsoft YaHei',Arial,Helvetica,sans-serif">
      <div style="display:none;max-height:0;overflow:hidden">#{escape(copy.preheader)}</div>
      <table role="presentation" class="page" width="100%" cellpadding="0" cellspacing="0" border="0" style="background-color:#ffffff"><tr><td align="center" style="padding:32px 24px 48px">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="max-width:510px;text-align:left">
          #{logo}
          <tr><td><h1 style="margin:0;font-size:24px;line-height:32px;font-weight:600;letter-spacing:-0.24px">#{escape(copy.title)}</h1></td></tr>
          <tr><td style="padding-top:24px">
            <table role="presentation" class="card" width="100%" cellpadding="0" cellspacing="0" border="0" style="background-color:#ffffff;border:1px solid #e6e6e6;border-radius:12px"><tr><td style="padding:20px 24px">
              <table role="presentation" cellpadding="0" cellspacing="0" border="0"><tr>
                #{tile(f, initial)}
                <td style="padding-left:14px" valign="middle">
                  <div style="font-size:18px;line-height:24px;font-weight:600;letter-spacing:-0.18px;word-break:break-word">#{escape(f.org_name)}</div>
                  <div class="muted" style="font-size:14px;line-height:20px;color:#7a7a7a">#{escape(copy.card)}</div>
                </td>
              </tr></table>
              #{if inviter_line == "", do: "", else: ~s(<div style="margin-top:14px;font-size:14px;line-height:20px"><span class="muted" style="color:#7a7a7a">#{escape(copy.invited_by)} </span>#{inviter_line}</div>)}
            </td></tr></table>
          </td></tr>
          #{button}
          <tr><td class="muted" style="padding-top:16px;font-size:14px;line-height:22px;color:#7a7a7a">#{escape(if f.url, do: copy.sign_in, else: copy.hint)}</td></tr>
          <tr><td style="padding-top:32px"><table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0"><tr><td class="rule" style="border-top:1px solid #e6e6e6"></td></tr></table></td></tr>
          <tr><td class="muted" style="padding-top:24px;font-size:14px;line-height:22px;color:#7a7a7a">#{escape(copy.ignore_short)}</td></tr>
          <tr><td class="muted" style="padding-top:8px;font-size:14px;line-height:22px;color:#7a7a7a">© #{f.year} AFK INC.</td></tr>
        </table>
      </td></tr></table>
    </body></html>
    """
  end

  # The workspace's face: its icon (an inline attachment), else its initial on a tile.
  defp tile(%{icon: %{}} = f, _initial),
    do:
      ~s(<td width="40" height="40" valign="middle" style="width:40px;height:40px"><img src="cid:#{@icon_cid}" alt="#{escape(f.org_name)}" width="40" height="40" style="display:block;width:40px;height:40px;border:0;border-radius:10px;object-fit:cover"></td>)

  defp tile(_f, initial),
    do:
      ~s(<td class="avatar" width="40" height="40" align="center" valign="middle" style="width:40px;height:40px;border-radius:10px;background-color:#141414;color:#ffffff;font-size:18px;line-height:40px;font-weight:600">#{escape(initial)}</td>)

  defp attachments(%{icon: %{content_type: type, base64: content}}),
    do: [
      %{
        "Name" => @icon_cid <> extension(type),
        "Content" => content,
        "ContentType" => type,
        "ContentID" => "cid:" <> @icon_cid
      }
    ]

  defp attachments(_fields), do: []

  defp extension("image/png"), do: ".png"
  defp extension("image/jpeg"), do: ".jpg"
  defp extension("image/gif"), do: ".gif"

  defp escape(value) do
    value
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&#39;")
  end
end
