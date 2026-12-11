defmodule SalixIM.CredentialRedactionTest do
  use SystemsClock.Case, async: true

  alias SalixIM.CredentialRedaction

  test "authorized tool text retains identities and refs but withholds credentials" do
    original =
      "mail ops@example.test about link://run/l001 and " <>
        "id 123e4567-e89b-12d3-a456-426614174000 at /var/secrets/key for <@U0123ABCD>"

    assert CredentialRedaction.redact_untrusted_text(original) == original

    for secret <- [
          "Bearer fixture-secret",
          "Bearer QUJDREVGRw",
          "Bearer YWJjZGVmZw==",
          "Bearer mF_9.B5f-4.1JqM",
          "Bearer abc123",
          "Bearer Token，且仅公开只读工具",
          "access_token=fixture-secret",
          "xoxb-fixture-secret",
          "https://user:fixture-password@example.test/file",
          "https://example.test/file?X-Amz-Signature=fixture-signature",
          "https://example.test/file?X-Goog-Signature=fixture-signature",
          "https://example.test/file?%74oken=fixture-token",
          "https://example.test/file#refresh_token=fixture-token",
          "https://example.test/file?pub_secret=fixture-secret"
        ] do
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
end
