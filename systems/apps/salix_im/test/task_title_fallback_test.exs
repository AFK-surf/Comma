defmodule SalixIM.TaskTitleFallbackTest do
  use ExUnit.Case, async: true

  alias SalixIM.TaskConversationInput

  test "preserves explicit trimmed title" do
    assert TaskConversationInput.resolve_task_title("  总结 X 短视频  ", "长内容") ==
             "总结 X 短视频"
  end

  test "derives title from first descriptive line when title is omitted or blank" do
    content = """
    在沙箱里下载并理解这条 X 视频，然后用中文写出内容总结。

    视频来源：https://example.com/status/123
    """

    assert TaskConversationInput.resolve_task_title(nil, content) ==
             "在沙箱里下载并理解这条 X 视频，然后用中文写出内容总结。"

    assert TaskConversationInput.resolve_task_title("   ", content) ==
             "在沙箱里下载并理解这条 X 视频，然后用中文写出内容总结。"
  end

  test "skips bare URL leading lines and strips markdown prefixes" do
    content = """
    https://example.com/video/42
    ## - Investigate queue lag alerts in staging
    More details here.
    """

    assert TaskConversationInput.resolve_task_title("", content) ==
             "Investigate queue lag alerts in staging"
  end

  test "truncates long content lines cleanly without splitting ASCII words mid-word" do
    long_en =
      "Review and merge all eight Team Workspace settings pull requests in dependency order on main"

    result = TaskConversationInput.resolve_task_title(nil, long_en)
    assert String.ends_with?(result, "…")
    assert String.length(result) <= 61
    refute result =~ ~r/dependenc…$/
  end

  test "preserves leading version numbers, dates, and issue numbers" do
    assert TaskConversationInput.resolve_task_title(nil, "3.5 版本发布说明") == "3.5 版本发布说明"
    assert TaskConversationInput.resolve_task_title(nil, "2026.12.02 日报") == "2026.12.02 日报"
    assert TaskConversationInput.resolve_task_title(nil, "#1234 修复登录超时") == "#1234 修复登录超时"
    assert TaskConversationInput.resolve_task_title(nil, "1. 修复登录超时") == "修复登录超时"
  end

  test "returns empty string when content is also blank so worker fallback applies" do
    assert TaskConversationInput.resolve_task_title("", "   \n  ") == ""
  end
end
