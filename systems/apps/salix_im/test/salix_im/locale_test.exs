defmodule SalixIM.LocaleTest do
  use ExUnit.Case, async: true

  alias SalixIM.Locale

  test "zh?/1 recognizes valid Chinese BCP-47 tags and rejects false prefixes" do
    for tag <- [
          "zh",
          "zh-CN",
          "zh-Hans",
          "zh_Hans",
          "ZH-HK",
          "zh-TW",
          "  zh-CN  ",
          "\tzh\n",
          :zh,
          :zh_cn
        ] do
      assert Locale.zh?(tag), "expected #{inspect(tag)} to be Chinese"
    end

    for tag <- [
          nil,
          "",
          "   ",
          "en",
          "en-US",
          "zh-",
          "zh_",
          "zh-   ",
          "zhx",
          "zhuang",
          :en,
          false,
          123
        ] do
      refute Locale.zh?(tag), "expected #{inspect(tag)} not to be Chinese"
    end
  end

  test "normalize/1 matches canonical zh-CN and en tags" do
    assert Locale.normalize("zh-CN") == "zh-CN"
    assert Locale.normalize("zh") == "zh-CN"
    assert Locale.normalize(" ZH_Hant ") == "zh-CN"
    assert Locale.normalize(:zh_cn) == "zh-CN"

    assert Locale.normalize("en") == "en"
    assert Locale.normalize("en-US") == "en"
    assert Locale.normalize(" EN_GB ") == "en"
    assert Locale.normalize(:en) == "en"

    for invalid <- [nil, "", "   ", "fr-FR", "zh-", "zhx", "enx", "en- ", 42] do
      assert Locale.normalize(invalid) == nil
    end
  end

  test "from_attrs/1 prefers metadata locale, ignores blanks, and tolerates malformed maps" do
    assert Locale.from_attrs(%{
             "metadata" => %{"locale" => "  zh-CN  "},
             "client_metadata" => %{"locale" => "en"}
           }) == "zh-CN"

    assert Locale.from_attrs(%{
             "metadata" => %{"locale" => "   "},
             "client_metadata" => %{"locale" => "zh-TW"}
           }) == "zh-TW"

    assert Locale.from_attrs(%{"metadata" => "invalid", "locale" => "zh"}) == "zh"
    assert Locale.from_attrs(%{"metadata" => nil}) == nil
    assert Locale.from_attrs(nil) == nil
  end

  test "join_names/2 formats zero, one, and multiple names per locale" do
    assert Locale.join_names([], true) == ""
    assert Locale.join_names([], false) == ""
    assert Locale.join_names([%{name: "Alice"}], true) == "Alice"
    assert Locale.join_names([%{name: "Alice"}], false) == "Alice"
    assert Locale.join_names([%{name: "Alice"}, %{name: "Bob"}], true) == "Alice、Bob"
    assert Locale.join_names([%{name: "Alice"}, %{name: "Bob"}], false) == "Alice and Bob"
    assert Locale.join_names(["A", "B", "C"], true) == "A、B、C"
    assert Locale.join_names(["A", "B", "C"], false) == "A, B and C"
    assert Locale.join_names([%{"name" => "甲"}, %{"name" => "乙"}], true) == "甲、乙"
  end
end
