defmodule BridgeForTeamsWeb.ResponseSanitizerTest do
  use ExUnit.Case, async: true

  alias BridgeForTeamsWeb.DashboardSwarmTaskDetail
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

  test "preserves documentation replies with placeholder tokens while redacting real or mixed credentials" do
    for guide <- [
          "Call the API with `Authorization: Bearer <GARDEN_TOKEN>` or `Authorization: Bearer ${TOKEN}` and `api_key: <YOUR_KEY>`.",
          "请设置 Authorization: Bearer <GARDEN_TOKEN>。",
          "请设置 Authorization: Bearer <GARDEN_TOKEN>，然后发送请求。"
        ] do
      assert ResponseSanitizer.sanitize(guide) == guide
      assert ResponseSanitizer.sanitize(%{"reply" => guide}) == %{"reply" => guide}
    end

    assert ResponseSanitizer.sanitize("Authorization: Bearer <TOKEN> and Bearer real_secret_999") ==
             "[REDACTED]"

    assert ResponseSanitizer.sanitize(
             "请设置 Authorization: Bearer <GARDEN_TOKEN>，Bearer real_secret_999"
           ) == "[REDACTED]"

    assert ResponseSanitizer.sanitize("Authorization: Basic dXNlcjpwYXNz") == "[REDACTED]"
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

  test "preserves MDEx-rendered placeholder guides in html fields while redacting real credentials" do
    for guide <- [
          "请设置 Authorization: Bearer <GARDEN_TOKEN>，然后把变量设为 Bearer ${API_KEY}。",
          "请设置 Authorization: Bearer <token>\n\n下一步去控制台点击保存。",
          "- Header: Authorization: Bearer <token>\n- 点击保存即可",
          "Authorization: Bearer <token>  \n填入你自己的 token。",
          "请设置 `Authorization: Bearer <GARDEN_TOKEN>`，然后把变量设为 `Bearer ${API_KEY}`、`Bearer {{TOKEN}}` 或 `Bearer [REDACTED]`。",
          """
          ```sh
          curl -H "Authorization: Bearer <GARDEN_TOKEN>" https://example.test/api
          export AUTH="Bearer ${API_KEY}"
          ```
          """,
          """
          ```json
          {"Authorization": "Bearer <GARDEN_TOKEN>", "api_key": "${API_KEY}"}
          ```
          """
        ] do
      html = DashboardSwarmTaskDetail.markdown_html(guide)
      block = %{"type" => "text", "html" => html}

      assert ResponseSanitizer.sanitize(block) == block,
             "expected placeholder html not to be redacted: #{inspect(html)}"

      assert ResponseSanitizer.sanitize(%{"summary_html" => html}) == %{"summary_html" => html}
    end

    for guide <- [
          "Authorization: Bearer <token>.",
          "请设置 Authorization: Bearer <token> 然后保存。",
          "Use Authorization: Bearer <token> in the header."
        ] do
      html = DashboardSwarmTaskDetail.markdown_html(guide)
      block = %{"type" => "text", "html" => html}

      assert html =~ "&lt;token&gt;",
             "expected placeholder tag to stay visible in rendered html: #{inspect(html)}"

      assert ResponseSanitizer.sanitize(block) == block,
             "expected placeholder html not to be redacted: #{inspect(html)}"
    end

    script_html = DashboardSwarmTaskDetail.markdown_html("<script>alert(1)</script>")
    refute script_html =~ "script"
    refute script_html =~ "alert"

    bold_html = DashboardSwarmTaskDetail.markdown_html("<b>bold</b>")
    assert bold_html == "<p>bold</p>"
    refute bold_html =~ "&lt;b&gt;"

    for secret <- [
          "请设置 Authorization: Bearer real_secret_999。",
          "请设置 `Authorization: Bearer real_secret_999`。",
          "请设置 Authorization: Bearer <token>\n\nBearer real_secret_999",
          "`Authorization: Bearer` real_secret_123",
          "Authorization: Bearer **real_secret_123**",
          "<b>Authorization: Bearer real_secret_123</b>",
          "Authorization: Bearer <sk-live-123456>",
          """
          ```json
          {"api_key": "real_secret_123"}
          ```
          """,
          "[download](https://example.test/file?a=1&token=secret_tok)",
          "[auth](https://lin:pw123@example.test/file)"
        ] do
      html = DashboardSwarmTaskDetail.markdown_html(secret)

      assert ResponseSanitizer.sanitize(%{"type" => "text", "html" => html}) == %{
               "type" => "text",
               "html" => "[REDACTED]"
             },
             "expected secret html to be redacted: #{inspect(html)}"
    end
  end
end
