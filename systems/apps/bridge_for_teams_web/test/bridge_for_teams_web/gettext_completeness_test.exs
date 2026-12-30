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
end
