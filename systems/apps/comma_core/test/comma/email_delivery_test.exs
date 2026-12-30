defmodule Comma.EmailDeliveryTest do
  use SystemsClock.Case, async: false

  test "Chinese codes keep purpose-specific warnings, expiration and escaped HTML" do
    for purpose <-
          ~w(email_login google_link apple_link ssh_enrollment account_deletion email_change_current email_change_new collaboration_guest) do
      message = Comma.EmailDelivery.render(purpose, "<123456>", %{"locale" => "zh-Hans"})
      assert message.html =~ ~s(lang="zh-Hans")
      assert message.html =~ "&lt;123456&gt;"
      assert message.text =~ "15 分钟"
      assert message.text =~ "联系邮箱"
      refute message.html =~ "Contact "
      refute message.html =~ "Hi,"
    end

    ssh = Comma.EmailDelivery.render("ssh_enrollment", "123456", %{locale: "zh", ttl_seconds: 90})
    assert ssh.text =~ "访问你的账号"
    assert ssh.html =~ "90 秒"
  end

  test "Apple link codes warn recipients to use them only for a link they started" do
    for {locale, subject, warning} <- [
          {"en", "Confirm your Apple account link",
           "Use this code only if you started linking Apple to your Comma account."},
          {"zh-CN", "确认关联 Apple 账号", "仅在你主动将 Apple 账号关联到 Comma 时使用此验证码。"}
        ] do
      message = Comma.EmailDelivery.render("apple_link", "123456", %{locale: locale})
      assert message.subject == subject
      assert message.text =~ warning
      assert message.html =~ warning
    end
  end

  test "localized invitations escape the host and task in the preheader" do
    notice =
      Comma.EmailDelivery.invitation(%{
        host: %{name: "<Lin>", email: "lin@example.com"},
        task_title: "<plan>",
        body: "一起协作",
        hint: "请查看收件箱",
        action: "查看邀请",
        url: "https://example.com",
        locale: "zh-CN"
      })

    assert notice.subject =~ "邀请你"
    assert notice.text =~ "任务：“<plan>”"
    assert notice.html =~ "&lt;Lin&gt;"
    assert notice.html =~ "&lt;plan&gt;"
    refute notice.html =~ "<plan>"
  end

  setup do
    origin = SystemsRuntime.fetch_env!(:comma_web, :web_cookie_origin)

    on_exit(fn ->
      SystemsRuntime.put_env(:comma_web, :web_cookie_origin, origin)
    end)
  end

  test "escapes HTML and preserves the authorization warning for SSH enrollment" do
    message = Comma.EmailDelivery.render("ssh_enrollment", "<123456>", %{ttl_seconds: 90})
    assert message.html =~ "&lt;123456&gt;"
    assert message.html =~ "This grants future account access to that key."
    assert message.text =~ "This grants future account access to that key."
    assert message.html =~ "90 seconds"
  end

  @tag skip: is_nil(System.get_env("COMMA_TEST_MAILPIT_URL"))
  test "SMTP delivers readable alternatives without attachments" do
    base = System.fetch_env!("COMMA_TEST_MAILPIT_URL")
    recipient = "smtp-template-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"

    assert :ok =
             Comma.EmailDelivery.SMTP.send_login_code(recipient, "456789", %{ttl_seconds: 120})

    response = Req.get!(base <> "/api/v1/search", params: [query: "to:" <> recipient])
    assert [%{"ID" => id} | _] = response.body["messages"]
    raw = Req.get!(base <> "/api/v1/message/#{id}/raw").body

    assert {"multipart", "alternative", _headers, _parameters, parts} =
             :mimemail.decode(raw, encoding: :none)

    assert [{"text", "plain", _, _, _}, {"text", "html", _, _, _}] = parts
    received = Req.get!(base <> "/api/v1/message/" <> id).body
    assert received["Text"] =~ "456789"
    assert received["HTML"] =~ "456789"
    assert received["HTML"] =~ "2 minutes"
    assert received["Inline"] == []
    assert received["Attachments"] == []
  end
end
