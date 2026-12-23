defmodule SalixStore.CredentialRedactionTest do
  use SystemsClock.Case, async: true

  alias SalixStore.CredentialRedaction

  test "authorized tool text retains identities and refs but withholds credentials" do
    original =
      "mail ops@example.test about link://run/l001 and " <>
        "id 123e4567-e89b-12d3-a456-426614174000 at /var/secrets/key for <@U0123ABCD>"

    assert CredentialRedaction.redact_untrusted_text(original) == original
    refute CredentialRedaction.contains_credential?(original)

    for secret <- [
          "Bearer fixture-secret",
          "Bearer QUJDREVGRw",
          "Bearer YWJjZGVmZw==",
          "Bearer mF_9.B5f-4.1JqM",
          "Bearer abc123",
          "Bearer Token，且仅公开只读工具",
          "api_key: sk_fixture_123",
          "access_token=fixture-secret",
          "id_token=eyJhbGciOiJIUzI1NiJ9.fixture",
          "oauth_token=oauth_fixture_123",
          "private_key=fixture-priv-key",
          "cookie: session_id=abc123",
          "set-cookie: session_id=xyz; HttpOnly",
          "xoxb-fixture-secret",
          "glpat-fixturetoken123456",
          "https://user:fixture-password@example.test/file",
          "https://example.test/file?X-Amz-Signature=fixture-signature",
          "https://example.test/file?X-Goog-Signature=fixture-signature",
          "https://example.test/file?%74oken=fixture-token",
          "https://example.test/file#refresh_token=fixture-token",
          "https://example.test/file?pub_secret=fixture-secret"
        ] do
      assert CredentialRedaction.contains_credential?(secret), "expected detection for #{secret}"
      result = CredentialRedaction.redact_untrusted_text(original <> " " <> secret)
      refute result =~ secret
      assert result == "[Credential-bearing source text withheld]"
    end

    ordinary = "https://example.test/file?project=123&view=token#section"
    assert CredentialRedaction.redact_untrusted_text(ordinary) == ordinary

    assert CredentialRedaction.withhold_bearer_credentials("先看 Bearer QUJDREVGRw 再说") ==
             "先看 [Bearer-credential withheld] 再说"

    withheld = CredentialRedaction.withhold_bearer_credentials("Authorization: Bearer abc123")
    assert CredentialRedaction.redact_untrusted_text(withheld) != withheld

    for co_located <- [
          "Bearer xoxb-catalogue-canary123",
          "Bearer Token and xoxb-catalogue-canary123",
          "Bearer -----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBg\n-----END PRIVATE KEY-----"
        ] do
      assert CredentialRedaction.withhold_bearer_credentials(co_located) == co_located
      assert CredentialRedaction.redact_untrusted_text(co_located) != co_located
    end
  end

  test "sanitize_url/2 strips userinfo and fragment and redacts secret query parameters" do
    url =
      "https://lin:pw123@example.test/hook?ok=1&api_key=k1&id_token=t1&oauth_token=o1#access_token=frag"

    sanitized = CredentialRedaction.sanitize_url(url)
    refute sanitized =~ "pw123"
    refute sanitized =~ "k1"
    refute sanitized =~ "t1"
    refute sanitized =~ "o1"
    refute sanitized =~ "frag"
    assert sanitized =~ "ok=1"
  end

  test "word boundaries avoid false positives while catching prefixed env vars and UTF-8 assignments" do
    for benign <- [
          "my_nonsecret=value",
          "cookie_policy: strict"
        ] do
      refute CredentialRedaction.contains_credential?(benign),
             "expected #{inspect(benign)} not to match as a credential"
    end

    for secret <- [
          "password: hunter2",
          ~s("api_key": "sk_test_123456"),
          "client_secret=fixture-secret-val",
          "PROD_API_KEY=fixture-secret-val",
          "X-Api-Key: fixture-key-123",
          "GITHUB_ACCESS_TOKEN=fixture-tok",
          "SLACK_CLIENT_SECRET=fixture-sec",
          "x-access-token: fixture-tok",
          "Authorization: 需要管理员审批"
        ] do
      assert CredentialRedaction.contains_credential?(secret),
             "expected #{inspect(secret)} to match as a credential"
    end
  end

  test "exempts template placeholder values while still rejecting real credentials and mixed strings" do
    for placeholder <- [
          "Authorization: Bearer <GARDEN_TOKEN>",
          "Authorization: Bearer ${TOKEN}",
          "Authorization: Bearer {{TOKEN}}",
          "Authorization: Bearer $TOKEN",
          "Authorization: Bearer ...",
          "Authorization: Bearer [REDACTED]",
          "Authorization: [Bearer-credential withheld]",
          "curl -H 'Authorization: Bearer <GARDEN_TOKEN>' https://monoid.garden/api/v1/repos",
          "Use `Authorization: Bearer ${TOKEN}` in the header.",
          "(Authorization: Bearer <GARDEN_TOKEN>).",
          "(Authorization: Bearer ${TOKEN}).",
          "(Authorization: Bearer <GARDEN_TOKEN>)，然后发送请求。",
          "请设置 Authorization: Bearer <GARDEN_TOKEN>。",
          "请设置 Authorization: Bearer <GARDEN_TOKEN>，然后发送请求。",
          "请设置 Authorization: Bearer ${TOKEN}，然后发送请求。",
          "请设置 Authorization: Bearer {{TOKEN}}。",
          "请设置 Authorization: Bearer $TOKEN，",
          "请设置 Authorization: Bearer ...。",
          "请设置 Authorization: Bearer [REDACTED]。",
          "（Authorization: Bearer <GARDEN_TOKEN>）",
          "api_key: <YOUR_KEY>，请替换",
          "api_key: <YOUR_KEY>",
          "api_key: <YOUR_API_KEY>",
          "api_key=${API_KEY}",
          "api_key: $API_KEY",
          "token={{TOKEN}}",
          "access_token={{TOKEN}}",
          ~s({"Authorization": "Bearer <GARDEN_TOKEN>", "api_key": "${API_KEY}"}),
          "Authorization: Bearer ，然后把变量设为 Bearer ${API_KEY}。",
          "Authorization: Bearer",
          "Bearer ${API_KEY}",
          "Bearer [REDACTED]"
        ] do
      refute CredentialRedaction.contains_credential?(placeholder),
             "expected placeholder #{inspect(placeholder)} not to match as a credential"

      assert CredentialRedaction.redact_untrusted_text(placeholder) == placeholder
    end

    assert CredentialRedaction.withhold_bearer_credentials("Authorization: Bearer <GARDEN_TOKEN>") ==
             "Authorization: Bearer <GARDEN_TOKEN>"

    assert CredentialRedaction.withhold_bearer_credentials(
             "请设置 Bearer <GARDEN_TOKEN>，再设置 Bearer real_secret_999。"
           ) == "请设置 Bearer <GARDEN_TOKEN>，再设置 [Bearer-credential withheld]。"

    for secret <- [
          "Bearer eyJhbGciOi...",
          "Bearer live_abc123",
          "Bearer tok_real_123",
          "Bearer {{TOKEN}}real_secret",
          "Bearer ${API_KEY}real_secret",
          "Bearer [REDACTED]real_secret",
          "Bearer [Bearer-credential withheld]real_secret",
          "Authorization: Bearer Token",
          "api_key: BearerToken123",
          "Authorization: Basic dXNlcjpwYXNz",
          "api_key=real_secret_123",
          "api_key=sk-test-12345",
          "api_key=${TOKEN})real_secret",
          "api_key=${TOKEN}.real_secret",
          "Authorization: Bearer <TOKEN> and Bearer real_secret_999",
          "api_key: <YOUR_KEY> and api_key: real_secret_123",
          "Authorization: Bearer <TOKEN>real_secret",
          "api_key=${TOKEN}real_secret",
          "Authorization: Bearer <GARDEN_TOKEN> xoxb-fixture-secret",
          "请设置 Authorization: Bearer <GARDEN_TOKEN>，Bearer real_secret_999",
          "请设置 Authorization: Bearer real_secret_999。"
        ] do
      assert CredentialRedaction.contains_credential?(secret),
             "expected #{inspect(secret)} to match as a credential"
    end
  end

  test "contains_html_credential?/1 handles rendered Markdown placeholders without missing HTML-embedded secrets" do
    for safe_html <- [
          "<p>请设置 Authorization: Bearer ，然后把变量设为 Bearer ${API_KEY}。</p>",
          "<p>请设置 Authorization: Bearer </p>\n<p>下一步去控制台点击保存。</p>",
          "<ul>\n<li>Header: Authorization: Bearer </li>\n<li>点击保存即可</li>\n</ul>",
          "<p>Authorization: Bearer <br />\n填入你自己的 token。</p>",
          "<p>请设置 <code>Authorization: Bearer &lt;GARDEN_TOKEN&gt;</code>，然后把变量设为 <code>Bearer ${API_KEY}</code>。</p>",
          "<pre><code class=\"language-json\">{&quot;Authorization&quot;: &quot;Bearer &lt;GARDEN_TOKEN&gt;&quot;, &quot;api_key&quot;: &quot;${API_KEY}&quot;}</code></pre>",
          "<p>请设置 Authorization: Bearer [REDACTED]。</p>",
          "<p><a href=\"https://example.test/docs?page=1&amp;view=token\" target=\"_blank\">docs</a></p>"
        ] do
      refute CredentialRedaction.contains_html_credential?(safe_html),
             "expected safe HTML #{inspect(safe_html)} not to match as a credential"
    end

    for secret_html <- [
          "<a href=\"https://example.test?a=1&amp;token=secret\">link</a>",
          "<a href=\"https://user:pw@example.test/file\">link</a>",
          "<p><span data-x=\"xoxb-fixture-secret\">hi</span></p>",
          "<pre><code>{&quot;api_key&quot;: &quot;real_secret_123&quot;}</code></pre>",
          "<sk-live-123456>",
          "Authorization: Bearer sk_live<p>_12345</p>",
          "<p>请设置 Authorization: Bearer </p>\n<p>Bearer real_secret_999</p>",
          "<p><code>Authorization: Bearer</code> real_secret_123</p>",
          "<p>Authorization: Bearer <b>real_secret_123</b></p>",
          "<p>Authorization: Bearer Token</p>",
          "<p>api_key: BearerToken123</p>"
        ] do
      assert CredentialRedaction.contains_html_credential?(secret_html),
             "expected secret HTML #{inspect(secret_html)} to match as a credential"
    end
  end
end
