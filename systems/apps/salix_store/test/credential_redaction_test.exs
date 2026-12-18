defmodule SalixStore.CredentialRedactionTest do
  use SystemsClock.Case, async: true

  alias SalixStore.CredentialRedaction

  test "detects and redacts credentials while keeping ordinary text and links intact" do
    plain = "Release lead is lin@example.com; see https://example.test/docs?project=123#top"
    assert CredentialRedaction.redact_untrusted_text(plain) == plain
    refute CredentialRedaction.contains_credential?(plain)

    for secret <- [
          "api_key: sk_fixture_123",
          "xoxb-fixture-secret",
          "https://user:pass@example.test/doc",
          "https://example.test/file?X-Amz-Signature=sig123"
        ] do
      assert CredentialRedaction.contains_credential?(secret)

      assert CredentialRedaction.redact_untrusted_text(secret) ==
               "[Credential-bearing source text withheld]"
    end

    assert CredentialRedaction.withhold_bearer_credentials("Header Bearer tok123 ok") ==
             "Header [Bearer-credential withheld] ok"
  end
end
