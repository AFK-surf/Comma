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
end
