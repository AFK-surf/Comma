defmodule SalixWeb.OAuthCallbackPageTest do
  use SystemsClock.Case, async: true

  alias SalixWeb.OAuthCallbackPage

  test "MCP aliases retain their identity even when they match a provider key" do
    assert OAuthCallbackPage.render("google") =~ "Successfully connected to Google Workspace"
    html = OAuthCallbackPage.render_mcp("google")
    assert html =~ "Successfully connected to google"
    assert OAuthCallbackPage.render_mcp("  ") =~ "Successfully connected to remote MCP"
  end

  test "MCP servers on a branded host show the vendor logo, chosen by host not alias" do
    posthog = OAuthCallbackPage.render_mcp("posthog", nil, "https://mcp.posthog.com/mcp")
    assert posthog =~ "posthog-p6"
    refute posthog =~ ~s(aria-label="MCP")
    assert posthog =~ "Successfully connected to posthog"

    assert OAuthCallbackPage.render_mcp("analytics", nil, "https://MCP-EU.PostHog.com/sse") =~
             "posthog-p6"

    stripe = OAuthCallbackPage.render_mcp("stripe", nil, "https://mcp.stripe.com")
    assert stripe =~ "#635BFF"
    refute stripe =~ ~s(aria-label="MCP")

    for url <- [
          nil,
          "https://mcp.example.com/mcp",
          "https://posthog.com.evil.io/mcp",
          "not a url"
        ] do
      html = OAuthCallbackPage.render_mcp("posthog", nil, url)
      refute html =~ "posthog-p6"
      assert html =~ ~s(aria-label="MCP")
    end
  end

  test "an MCP named after its server host shows the host's brand name" do
    for name <- ["api-mobbin-com", "api.mobbin.com", ""] do
      html = OAuthCallbackPage.render_mcp(name, nil, "https://api.mobbin.com/mcp")
      assert html =~ "Successfully connected to Mobbin<"
    end

    assert OAuthCallbackPage.render_mcp("mcp-posthog-com", nil, "https://mcp.posthog.com/mcp") =~
             "connected to PostHog<"

    assert OAuthCallbackPage.render_mcp("mcp.example.co.uk", nil, "https://mcp.example.co.uk") =~
             "connected to Example<"

    assert OAuthCallbackPage.render_mcp("10-0-0-1", nil, "http://10.0.0.1:8080/mcp") =~
             "connected to 10.0.0.1<"

    assert OAuthCallbackPage.render_mcp("Design refs", nil, "https://api.mobbin.com/mcp") =~
             "connected to Design refs<"
  end

  test "the generic MCP logo is an intact image" do
    html = OAuthCallbackPage.render_mcp("docs")
    [_, png] = Regex.run(~r/data:image\/png;base64,([^"]+)/, html)
    png = Base.decode64!(png)

    # Every PNG chunk's CRC matches, so browsers draw the whole logo.
    assert <<137, "PNG", 13, 10, 26, 10, chunks::binary>> = png
    assert png_chunks_intact?(chunks)
  end

  defp png_chunks_intact?(<<>>), do: true

  defp png_chunks_intact?(
         <<len::32, type::binary-4, data::binary-size(len), crc::32, rest::binary>>
       ),
       do: :erlang.crc32(type <> data) == crc and png_chunks_intact?(rest)

  defp png_chunks_intact?(_truncated), do: false

  test "MCP success escapes the user-controlled alias" do
    html = OAuthCallbackPage.render_mcp(~s|<script>alert("alias")</script>|)
    refute html =~ "<script>"
    assert html =~ "&lt;script&gt;"
    assert html =~ "You can close this window now."
  end

  test "MCP failure escapes the error and does not claim success" do
    html = OAuthCallbackPage.render_mcp("docs", "Denied <script>alert(1)</script>")
    assert html =~ "Authorization failed"
    assert html =~ "Denied &lt;script&gt;"
    refute html =~ "Successfully connected"
    refute html =~ "You can close this window now."
    refute html =~ "<script>"
  end

  test "Feishu and Lark callbacks show product name and escape connected account identity" do
    for {provider, label} <- [{"feishu", "Feishu"}, {"lark", "Lark"}] do
      html =
        OAuthCallbackPage.render(provider, nil, %{
          "name" => "Lin <script>x</script>",
          "open_id" => "ou_lin_<b>1</b>",
          "alias" => "#{provider}-member",
          "workspace_name" => "Acme <Team>",
          "tenant" => "ten_internal_secret"
        })

      assert html =~ "Successfully connected to #{label}"
      assert html =~ "Connected account:"
      assert html =~ "Lin &lt;script&gt;x&lt;/script&gt;"
      assert html =~ "ou_lin_&lt;b&gt;1&lt;/b&gt;"
      assert html =~ "#{provider}-member"
      assert html =~ "Acme &lt;Team&gt;"
      refute html =~ "ten_internal_secret"
      refute html =~ "<script>"
      refute html =~ "<b>1</b>"
    end
  end
end
