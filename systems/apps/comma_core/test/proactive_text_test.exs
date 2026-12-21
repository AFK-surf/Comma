defmodule Comma.ProactiveTextTest do
  use ExUnit.Case, async: true

  alias Comma.ProactiveText

  test "blank_to_nil trims binaries and rejects empty or non-binary values" do
    assert ProactiveText.blank_to_nil("  hello  ") == "hello"
    assert ProactiveText.blank_to_nil("   ") == nil
    assert ProactiveText.blank_to_nil("") == nil
    assert ProactiveText.blank_to_nil(nil) == nil
    assert ProactiveText.blank_to_nil(123) == nil
  end

  test "slice_utf8 bounds byte size without splitting multi-byte graphemes" do
    assert ProactiveText.slice_utf8("hello", 10) == "hello"
    assert ProactiveText.slice_utf8("你好世界", 6) == "你好"
    assert ProactiveText.slice_utf8("你好世界", 7) == "你好"
    assert ProactiveText.slice_utf8("ab😀cd", 5) == "ab"
    assert ProactiveText.slice_utf8("ab😀cd", 6) == "ab😀"
    assert ProactiveText.slice_utf8(nil, 10) == ""
    assert ProactiveText.slice_utf8("abc", 0) == ""
  end

  test "term_in_text? enforces word boundaries on ASCII single and multi-word terms while matching CJK substrings" do
    assert ProactiveText.term_in_text?("Cue", "Cue Team standup")
    refute ProactiveText.term_in_text?("Cue", "Rescue mission update")

    assert ProactiveText.term_in_text?("Final Fantasy", "New Final Fantasy VII Rebirth sale")
    refute ProactiveText.term_in_text?("Final Fantasy", "Semifinal Fantasy football league")

    assert ProactiveText.term_in_text?("星海山水", "今日星海山水更新日志")
    refute ProactiveText.term_in_text?("", "anything")
    refute ProactiveText.term_in_text?("Cue", "")
  end

  test "scan_https_urls extracts https URLs and strips trailing punctuation" do
    text = "See https://example.com/a/b., and (https://github.com/AFK-surf/Cue/pull/1)."

    assert ProactiveText.scan_https_urls(text) == [
             "https://example.com/a/b",
             "https://github.com/AFK-surf/Cue/pull/1"
           ]

    assert ProactiveText.scan_https_urls("http://insecure.example.com") == []
    assert ProactiveText.scan_https_urls(nil) == []
  end

  test "scan_https_urls and strip_trailing_url_punct preserve balanced parentheses inside URLs while stripping unmatched outer parens" do
    text =
      "Check https://en.wikipedia.org/wiki/Foo_(bar). and (https://en.wikipedia.org/wiki/Baz_(qux))."

    assert ProactiveText.scan_https_urls(text) == [
             "https://en.wikipedia.org/wiki/Foo_(bar)",
             "https://en.wikipedia.org/wiki/Baz_(qux)"
           ]

    assert ProactiveText.strip_trailing_url_punct("https://en.wikipedia.org/wiki/Foo_(bar).") ==
             "https://en.wikipedia.org/wiki/Foo_(bar)"

    assert ProactiveText.strip_trailing_url_punct("https://en.wikipedia.org/wiki/Foo_(bar))") ==
             "https://en.wikipedia.org/wiki/Foo_(bar)"

    assert ProactiveText.strip_trailing_url_punct("https://example.com/a).") ==
             "https://example.com/a"
  end

  test "R2-E15: clip_utf8_bytes truncates 60 Chinese characters (180 bytes) at valid UTF-8 boundary <= 160 bytes" do
    cjk60 = String.duplicate("中", 60)
    assert byte_size(cjk60) == 180

    clipped = ProactiveText.clip_utf8_bytes(cjk60, 160)
    assert byte_size(clipped) <= 160
    assert byte_size(clipped) == 159
    assert String.valid?(clipped)
    assert String.length(clipped) == 53
  end
end
