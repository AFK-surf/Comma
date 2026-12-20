defmodule BridgeForTeamsWeb.ResponseSanitizerTest do
  use ExUnit.Case, async: true

  alias BridgeForTeamsWeb.ResponseSanitizer

  test "redacts expanded secret keys including header-style cookie and token fields" do
    input = %{
      "api_key" => "k1",
      "access_token" => "t1",
      "id_token" => "t2",
      "private_key" => "pk1",
      "cookie" => "sid=abc",
      "set-cookie" => "sid=xyz; HttpOnly",
      "oauth_token" => "ot1",
      "authorization" => "Bearer secret",
      "safe_field" => "ok"
    }

    sanitized = ResponseSanitizer.sanitize(input)

    for key <-
          ~w(api_key access_token id_token private_key cookie set-cookie oauth_token authorization) do
      assert sanitized[key] == "[REDACTED]", "expected #{key} to be redacted"
    end

    assert sanitized["safe_field"] == "ok"
  end

  test "strips URL userinfo and fragment and redacts secret query params" do
    url =
      "https://lin:secret-pass@example.test/cb?code=ok&access_token=tok1&api_key=k1#id_token=frag"

    sanitized = ResponseSanitizer.sanitize_url(url)
    refute sanitized =~ "secret-pass"
    refute sanitized =~ "tok1"
    refute sanitized =~ "k1"
    refute sanitized =~ "frag"
    assert sanitized =~ "code=ok"
  end

  test "redacts credential-bearing raw strings while preserving ordinary strings" do
    assert ResponseSanitizer.sanitize("normal status message") == "normal status message"
    assert ResponseSanitizer.sanitize("Bearer eyJhbGciOiJIUzI1NiJ9.secret") == "[REDACTED]"
    assert ResponseSanitizer.sanitize("api_key=fixture_secret_123") == "[REDACTED]"
  end

  test "sanitizes signed URL strings in-place instead of replacing the entire URL with [REDACTED]" do
    signed =
      "https://lin:pw@cdn.example.test/file.pdf?page=1&token=secret_tok&sig=deadbeef#frag=1"

    sanitized = ResponseSanitizer.sanitize(%{"link" => signed})
    refute sanitized["link"] == "[REDACTED]"
    assert String.starts_with?(sanitized["link"], "https://cdn.example.test/file.pdf?")
    assert sanitized["link"] =~ "page=1"
    refute sanitized["link"] =~ "pw"
    refute sanitized["link"] =~ "secret_tok"
    refute sanitized["link"] =~ "deadbeef"
    refute sanitized["link"] =~ "frag"
  end
end
