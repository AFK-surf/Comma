defmodule BridgeForTeamsWeb.GettextCompletenessTest do
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  test "every direct gettext literal has a reviewed Simplified Chinese translation and template entry" do
    messages =
      Expo.PO.parse_file!(Path.join(@root, "priv/gettext/zh_Hans/LC_MESSAGES/default.po")).messages

    for message <- messages do
      refute Expo.Message.has_flag?(message, "fuzzy"), inspect(message.msgid)
      forms = if is_map(message.msgstr), do: Map.values(message.msgstr), else: [message.msgstr]

      for form <- forms do
        assert String.trim(IO.iodata_to_binary(form)) != "", inspect(message.msgid)
      end
    end

    literals =
      for path <- Path.wildcard(Path.join(@root, "lib/**/*.{ex,heex}")),
          [_, literal] <- Regex.scan(~r/\bgettext\(\s*"((?:\\.|[^"\\])+)"/, File.read!(path)),
          into: MapSet.new(),
          do: Macro.unescape_string(literal)

    assert MapSet.size(literals) > 0
    template = Expo.PO.parse_file!(Path.join(@root, "priv/gettext/default.pot")).messages

    for catalog <- [messages, template] do
      translated =
        for %{msgctxt: nil, msgid: id} <- catalog, into: MapSet.new(), do: IO.iodata_to_binary(id)

      assert MapSet.difference(literals, translated) == MapSet.new()
    end
  end

  test "English errors.po renders real singular and plural forms without (s)" do
    Gettext.with_locale(BridgeForTeamsWeb.Gettext, "en", fn ->
      assert BridgeForTeamsWeb.Dashboard.CoreComponents.translate_error(
               {"should be at least %{count} character(s)", [count: 1]}
             ) == "should be at least 1 character"

      assert BridgeForTeamsWeb.Dashboard.CoreComponents.translate_error(
               {"should be at least %{count} character(s)", [count: 2]}
             ) == "should be at least 2 characters"

      assert BridgeForTeamsWeb.Dashboard.CoreComponents.translate_error(
               {"should be at most %{count} character(s)", [count: 1]}
             ) == "should be at most 1 character"

      assert BridgeForTeamsWeb.Dashboard.CoreComponents.translate_error(
               {"should be at most %{count} character(s)", [count: 5]}
             ) == "should be at most 5 characters"

      assert BridgeForTeamsWeb.Dashboard.CoreComponents.translate_error(
               {"should have %{count} item(s)", [count: 1]}
             ) == "should have 1 item"

      assert BridgeForTeamsWeb.Dashboard.CoreComponents.translate_error(
               {"should have %{count} item(s)", [count: 3]}
             ) == "should have 3 items"
    end)
  end

  test "user-facing Gettext errors hide internal Salix name and include next steps" do
    Gettext.with_locale(BridgeForTeamsWeb.Gettext, "en", fn ->
      msg = Gettext.gettext(BridgeForTeamsWeb.Gettext, "Salix is unavailable. Retry shortly.")
      assert msg == "Service is temporarily unavailable. Try again shortly."
      refute msg =~ "Salix"

      cfg = Gettext.gettext(BridgeForTeamsWeb.Gettext, "Could not save the configuration.")
      assert cfg =~ "Try again."

      plugin = Gettext.gettext(BridgeForTeamsWeb.Gettext, "Couldn't save the plugin.")
      assert plugin =~ "try again."

      place1 =
        Gettext.gettext(
          BridgeForTeamsWeb.Gettext,
          "Choose Salix, a sandbox, the Cloud VM or a station that takes Tasks."
        )

      refute place1 =~ "Salix"

      place2 =
        Gettext.gettext(
          BridgeForTeamsWeb.Gettext,
          "Choose Salix, a sandbox, the Cloud VM or a station of this swarm."
        )

      refute place2 =~ "Salix"

      assert Gettext.gettext(
               BridgeForTeamsWeb.Gettext,
               "Couldn't save the Signal number (%{reason}).",
               reason: "invalid"
             ) =~ "try again"

      assert Gettext.gettext(BridgeForTeamsWeb.Gettext, "Could not run Lark checks.") =~ "Retry"

      assert Gettext.gettext(BridgeForTeamsWeb.Gettext, "Couldn't refresh the devices.") =~
               "Retry"

      assert Gettext.gettext(BridgeForTeamsWeb.Gettext, "Could not run Slack bot checks.") =~
               "Retry"
    end)

    Gettext.with_locale(BridgeForTeamsWeb.Gettext, "zh_Hans", fn ->
      msg = Gettext.gettext(BridgeForTeamsWeb.Gettext, "Salix is unavailable. Retry shortly.")
      assert msg == "服务暂时不可用，稍后重试。"
      refute msg =~ "Salix"

      cfg = Gettext.gettext(BridgeForTeamsWeb.Gettext, "Could not save the configuration.")
      assert cfg =~ "重试"

      place1 =
        Gettext.gettext(
          BridgeForTeamsWeb.Gettext,
          "Choose Salix, a sandbox, the Cloud VM or a station that takes Tasks."
        )

      refute place1 =~ "Salix"

      place2 =
        Gettext.gettext(
          BridgeForTeamsWeb.Gettext,
          "Choose Salix, a sandbox, the Cloud VM or a station of this swarm."
        )

      refute place2 =~ "Salix"

      assert Gettext.gettext(
               BridgeForTeamsWeb.Gettext,
               "Couldn't save the Signal number (%{reason}).",
               reason: "invalid"
             ) =~ "重试"

      assert Gettext.gettext(BridgeForTeamsWeb.Gettext, "Could not run Lark checks.") =~ "重试"
      assert Gettext.gettext(BridgeForTeamsWeb.Gettext, "Couldn't refresh the devices.") =~ "重试"
      assert Gettext.gettext(BridgeForTeamsWeb.Gettext, "Could not run Slack bot checks.") =~ "重试"
    end)
  end

  test "zh_Hans default.po uses unified workspace wording, curly quotes, and single-char ellipses" do
    messages =
      Expo.PO.parse_file!(Path.join(@root, "priv/gettext/zh_Hans/LC_MESSAGES/default.po")).messages

    for message <- messages do
      forms = if is_map(message.msgstr), do: Map.values(message.msgstr), else: [message.msgstr]

      for form <- forms do
        text = IO.iodata_to_binary(form)
        refute text =~ "工作空间", inspect({message.msgid, text})
        refute text =~ "工位", inspect({message.msgid, text})
        refute text =~ ~r/[「」]/u, inspect({message.msgid, text})
        refute text =~ "...", inspect({message.msgid, text})
        refute text =~ ~r/[\p{Han}”」）],\s*|,\s*[\p{Han}“（]/u, inspect({message.msgid, text})
        refute text =~ ~r/申(?!请)|邀(?!请)/u, inspect({message.msgid, text})
      end
    end
  end
end
