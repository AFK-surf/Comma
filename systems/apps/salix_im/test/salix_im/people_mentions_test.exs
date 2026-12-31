defmodule SalixIM.PeopleMentionsTest do
  use ExUnit.Case, async: true

  alias SalixIM.{ConversationActor, RequestMention, ShareMention}

  describe "ShareMention.parse/2" do
    test "strips leading mentions and keeps in-sentence mentions as @name" do
      assert {:ok, leading} =
               ShareMention.parse("[Alice](comma:share/usr_1) Plan the offsite.")

      assert leading.text == "Plan the offsite."
      assert leading.people == [%{id: "usr_1", name: "Alice"}]

      assert {:ok, multi_leading} =
               ShareMention.parse(
                 "[Alice](comma:share/usr_1) [Bob](comma:share/usr_2) Plan the offsite."
               )

      assert multi_leading.text == "Plan the offsite."

      assert {:ok, inline} =
               ShareMention.parse(
                 "帮我问问 [zanwei.guo@cue.surf](comma:share/usr_1) ，他的小红书监控是怎么不触发风控的"
               )

      assert inline.text == "帮我问问 @zanwei.guo@cue.surf ，他的小红书监控是怎么不触发风控的"
      assert inline.people == [%{id: "usr_1", name: "zanwei.guo@cue.surf"}]

      assert {:ok, mixed} =
               ShareMention.parse("[Alice](comma:share/usr_1) 帮我问下 [Bob](comma:share/usr_2) 进度")

      assert mixed.text == "帮我问下 @Bob 进度"

      assert {:ok, only_mention} = ShareMention.parse("  [Alice](comma:share/usr_1)  ")
      assert only_mention.text == ""
    end
  end

  describe "RequestMention.parse/2" do
    test "strips leading mentions and keeps in-sentence mentions as @name" do
      assert {:ok, leading} =
               RequestMention.parse("[Alice](comma:request/trg_1) Review the deck.")

      assert leading.text == "Review the deck."

      assert {:ok, multi_leading} =
               RequestMention.parse(
                 "[Alice](comma:request/trg_1) [Bob](comma:request/trg_2) Book the room."
               )

      assert multi_leading.text == "Book the room."

      assert {:ok, inline} =
               RequestMention.parse("帮我问问 [Alice](comma:request/trg_1) 进展如何")

      assert inline.text == "帮我问问 @Alice 进展如何"

      assert {:ok, only_mention} = RequestMention.parse("[Alice](comma:request/trg_1)")
      assert only_mention.text == ""
    end

    test "strips attachment blocks without leaking paths and falls back blank labels" do
      msg =
        "[Alice](comma:request/trg_1) 帮我看下这个需求\n\n" <>
          "Attached files in your workspace:\n" <>
          "- spec.pdf (workspace file: /uploads/aaaaaaaaaaaaaaaaaaaaaa-spec.pdf)\n\n" <>
          "Attached local files on the sender's computer:\n" <>
          "- secret.txt (local path: /Users/private/secret.txt)"

      assert {:ok, parsed} = RequestMention.parse(msg)
      assert parsed.text == "帮我看下这个需求"
      assert parsed.files == 2

      files_only =
        "[Alice](comma:request/trg_1) I've attached some files:\n\n" <>
          "Attached local files on the sender's computer:\n" <>
          "- secret.txt (local path: /Users/private/secret.txt)"

      assert {:ok, empty_parsed} = RequestMention.parse(files_only)
      assert empty_parsed.text == ""
      assert empty_parsed.files == 1

      assert {:ok, blank_req} = RequestMention.parse("[   ](comma:request/trg_1) hello")
      assert blank_req.recipients == [%{grant: "trg_1", name: "trg_1"}]

      assert {:ok, blank_share} = ShareMention.parse("[   ](comma:share/usr_1) hello")
      assert blank_share.people == [%{id: "usr_1", name: "usr_1"}]
    end
  end

  describe "ConversationActor.worker_named?/1" do
    test "matches @Comma and @Worker after CJK text and punctuation, not inside emails" do
      assert ConversationActor.worker_named?(%{"content" => "帮我看下@Comma 总结一下"})
      assert ConversationActor.worker_named?(%{"content" => "帮我看下@Comma总结一下"})
      assert ConversationActor.worker_named?(%{"content" => "你好，@Worker 看下"})
      assert ConversationActor.worker_named?(%{"content" => "@Comma please summarize"})
      refute ConversationActor.worker_named?(%{"content" => "contact admin@comma.surf"})
      refute ConversationActor.worker_named?(%{"content" => "@CommaBot hello"})
    end
  end
end
