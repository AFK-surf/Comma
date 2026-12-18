defmodule CommaWeb.AppStoreConnectStudio.SummaryFormatterTest do
  use ExUnit.Case, async: true

  alias CommaWeb.AppStoreConnectStudio.SummaryFormatter

  test "the client's locale wins over the browser's Accept-Language" do
    assert SummaryFormatter.resolve_lang("en-US,en;q=0.9", %{"locale" => "zh-CN"}, nil) == :zh
    assert SummaryFormatter.resolve_lang("zh-CN", %{"locale" => "en"}, nil) == :en
    assert SummaryFormatter.resolve_lang("zh-CN", %{}, nil) == :zh
  end

  test "a line lists its facts without a middle dot" do
    assert SummaryFormatter.format_item("testflight", %{latest_version: "23", active: 2}, :en) ==
             {"Latest #23, 2 active", "neutral"}

    assert SummaryFormatter.format_item("testflight", %{latest_version: "23", active: 2}, :zh) ==
             {"最新构建 #23，2 个可用", "neutral"}
  end
end
