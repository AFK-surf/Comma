defmodule SalixIM.SlackManifestTest do
  use ExUnit.Case, async: true

  alias SalixIM.ProviderHTTP

  defp names(app_name) do
    manifest = ProviderHTTP.slack_manifest(app_name).manifest
    {manifest["display_information"]["name"], manifest["features"]["bot_user"]["display_name"]}
  end

  test "keeps a UTF-8 app name and gives Slack an ASCII bot display name" do
    assert names("客服同事") == {"客服同事", "Comma"}
    assert names("客服 Support Bot!") == {"客服 Support Bot!", "Support Bot"}
    assert names("🤖!!!") == {"🤖!!!", "Comma"}
    assert names("  ") == {"Comma", "Comma"}
  end

  test "falls back to Comma instead of a reserved Slack handle" do
    for name <- ["Slackbot", "Slack", "general", "all", "me"] do
      assert names(name) == {name, "Comma"}
      assert names("客服 " <> name) == {"客服 " <> name, "Comma"}
    end
  end

  test "keeps valid ASCII names unchanged" do
    for name <- [
          "Acme Bridge Bot",
          "Salix Staging Slack Bot",
          "bft.ifc",
          "vanta.sre",
          "ops_bot-2",
          "_ops",
          "bridge-",
          "Acme  Bridge",
          "Slackbot-"
        ] do
      assert names(name) == {name, name}
    end
  end

  test "truncates the app name to 35 characters and the bot display name to 80" do
    {app, _bot} = names(String.duplicate("客服", 30))
    assert app == String.duplicate("客服", 17) <> "客"

    {app, bot} = names(String.duplicate("a", 100))
    assert app == String.duplicate("a", 35)
    assert bot == String.duplicate("a", 80)
  end
end
