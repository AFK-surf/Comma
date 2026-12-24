defmodule CommaWeb.ProactiveOtpFastPathTest do
  use SystemsClock.Case, async: true

  alias CommaWeb.ProactiveOtpFastPath

  @now_ms 1_796_823_000_000

  defp fresh_mail(overrides) do
    ts = DateTime.from_unix!(@now_ms - 90_000, :millisecond) |> DateTime.to_iso8601()

    Map.merge(
      %{
        "toolkit" => "gmail",
        "relationship" => "awaiting_your_reply",
        "title" => "Login Verification Code",
        "excerpt" => "",
        "facts" => %{"messageTimestamp" => ts},
        "context" => %{"text" => ""}
      },
      overrides
    )
  end

  test "extract_unique_code handles English, Chinese, Spanish, alphanumeric, hyphenated, and spaced OTPs while rejecting ambiguity" do
    # Alphanumeric code after cue (Nexitally-style) duplicated in subject & body -> single unique token
    assert {:ok, "4756CF"} =
             ProactiveOtpFastPath.extract_unique_code(
               fresh_mail(%{
                 "title" => "Nexitally Login Verification Code",
                 "excerpt" => "Your verification code is: 4756CF",
                 "context" => %{
                   "text" =>
                     "sender: Nexitally <no-reply@nexitally.com>\nYour verification code is: 4756CF\nValid for 10 minutes. Copyright 2026 Nexitally."
                 }
               })
             )

    # Chinese payment/login code
    assert {:ok, "839201"} =
             ProactiveOtpFastPath.extract_unique_code(
               fresh_mail(%{
                 "title" => "您的支付验证码为：839201",
                 "context" => %{"text" => "您的支付验证码为：839201，请在5分钟内输入。"}
               })
             )

    # Spanish login code on standalone line
    assert {:ok, "482910"} =
             ProactiveOtpFastPath.extract_unique_code(
               fresh_mail(%{
                 "title" => "Tu código de inicio de sesión",
                 "context" => %{"text" => "Usa este código para entrar:\n\n482910\n\n© 2026 Acme"}
               })
             )

    # Code before cue ("123456 is your verification code")
    assert {:ok, "123456"} =
             ProactiveOtpFastPath.extract_unique_code(
               fresh_mail(%{
                 "title" => "123456 is your verification code",
                 "context" => %{"text" => "123456 is your verification code for Example."}
               })
             )

    # Hyphenated 6-digit code
    assert {:ok, "482-910"} =
             ProactiveOtpFastPath.extract_unique_code(
               fresh_mail(%{
                 "title" => "Sign-in code",
                 "context" => %{"text" => "Enter 482-910 to verify your sign-in."}
               })
             )

    # Spaced digits on standalone line
    assert {:ok, "918273"} =
             ProactiveOtpFastPath.extract_unique_code(
               fresh_mail(%{
                 "title" => "Verification code",
                 "context" => %{"text" => "Your one-time passcode:\n9 1 8 2 7 3\nDo not share."}
               })
             )

    # URLs, timestamps, IPs, currency, and copyright years do not confuse extraction
    assert {:ok, "654321"} =
             ProactiveOtpFastPath.extract_unique_code(
               fresh_mail(%{
                 "title" => "Security code",
                 "context" => %{
                   "text" =>
                     "Request from 192.168.1.100 at 2026-12-09 13:32:00 for $1200 plan.\nhttps://example.com/verify/999888\nSecurity code: 654321\n© 2026 Example"
                 }
               })
             )

    # Two distinct code tokens -> fail closed (:none)
    assert :none ==
             ProactiveOtpFastPath.extract_unique_code(
               fresh_mail(%{
                 "title" => "Verification codes",
                 "context" => %{
                   "text" => "Verification code: 123456\nBackup code: 654321"
                 }
               })
             )

    # Magic sign-in link with no code -> fail closed (:none)
    assert :none ==
             ProactiveOtpFastPath.extract_unique_code(
               fresh_mail(%{
                 "title" => "Sign in to Example",
                 "context" => %{
                   "text" => "Click https://example.com/magic/998877 to sign in. © 2026 Example"
                 }
               })
             )
  end

  test "candidate_code enforces toolkit, non-junk, freshness, single-member, and complete context gates" do
    valid =
      fresh_mail(%{
        "title" => "Nexitally Login Verification Code",
        "context" => %{"text" => "Your verification code is 4756CF"}
      })

    assert {:ok, "4756CF"} = ProactiveOtpFastPath.candidate_code(valid, @now_ms)

    # Slack, junk folder, expired (>10m), unknown timestamp, truncated, unread attachments, multi-member all rejected.
    assert :none ==
             ProactiveOtpFastPath.candidate_code(Map.put(valid, "toolkit", "slack"), @now_ms)

    assert :none ==
             ProactiveOtpFastPath.candidate_code(
               Map.put(valid, "relationship", "in_your_junk_folder"),
               @now_ms
             )

    expired_ts =
      DateTime.from_unix!(@now_ms - 11 * 60 * 1_000, :millisecond) |> DateTime.to_iso8601()

    assert :none ==
             ProactiveOtpFastPath.candidate_code(
               put_in(valid, ["facts", "messageTimestamp"], expired_ts),
               @now_ms
             )

    assert :none ==
             ProactiveOtpFastPath.candidate_code(Map.put(valid, "facts", %{}), @now_ms)

    assert :none ==
             ProactiveOtpFastPath.candidate_code(
               put_in(valid, ["context", "truncated"], true),
               @now_ms
             )

    assert :none ==
             ProactiveOtpFastPath.candidate_code(
               put_in(valid, ["context", "attachments"], "unread"),
               @now_ms
             )

    assert :none ==
             ProactiveOtpFastPath.candidate_code(
               Map.put(valid, "members", [valid, valid]),
               @now_ms
             )
  end

  test "format_message renders localized deterministic copy with security disclaimer" do
    assert ProactiveOtpFastPath.format_message("Nexitally", "4756CF", "zh-CN") ==
             "Nexitally 验证码：4756CF。如果不是你本人操作，请忽略并检查账号安全。"

    assert ProactiveOtpFastPath.format_message(nil, "4756CF", "zh") ==
             "登录验证码：4756CF。如果不是你本人操作，请忽略并检查账号安全。"

    assert ProactiveOtpFastPath.format_message("Nexitally", "4756CF", "en") ==
             "Your Nexitally verification code is 4756CF. If this wasn't you, ignore it and check your account security."
  end

  test "freshness/2 classifies fresh, expired, future-skewed, and missing timestamps consistently" do
    assert :fresh == ProactiveOtpFastPath.freshness(fresh_mail(%{}), @now_ms)

    expired_ts =
      DateTime.from_unix!(@now_ms - 10 * 60 * 1_000 - 1, :millisecond) |> DateTime.to_iso8601()

    assert :expired ==
             ProactiveOtpFastPath.freshness(
               fresh_mail(%{"facts" => %{"messageTimestamp" => expired_ts}}),
               @now_ms
             )

    future_ts =
      DateTime.from_unix!(@now_ms + 60 * 1_000 + 1, :millisecond) |> DateTime.to_iso8601()

    assert :unknown ==
             ProactiveOtpFastPath.freshness(
               fresh_mail(%{"facts" => %{"messageTimestamp" => future_ts}}),
               @now_ms
             )

    assert :unknown == ProactiveOtpFastPath.freshness(fresh_mail(%{"facts" => %{}}), @now_ms)
  end

  test "evaluate_answer prefers canonical facts.sender when quote author is absent" do
    matter =
      fresh_mail(%{
        "toolkit" => "outlook",
        "title" => "Verification code",
        "facts" => %{
          "messageTimestamp" =>
            DateTime.from_unix!(@now_ms - 30_000, :millisecond) |> DateTime.to_iso8601(),
          "sender" => "Linear Security <no-reply@linear.app>"
        },
        "context" => %{"text" => "Your code is 654321"}
      })

    answer = %{"answers" => %{"active_login_code" => %{"probability_bp" => 9_500}}}

    assert {:fast_pass, _item, msg} =
             ProactiveOtpFastPath.evaluate_answer(matter, "654321", "zh-CN", answer)

    assert msg =~ "Linear Security 验证码：654321"
  end

  test "verification_code_payload builds structured payload when unique code matches text" do
    matter =
      fresh_mail(%{
        "title" => "Acme Cloud verification code 482910",
        "facts" => %{
          "messageTimestamp" =>
            DateTime.from_unix!(@now_ms - 90_000, :millisecond) |> DateTime.to_iso8601(),
          "sender" => "Acme Cloud <no-reply@acme.example>"
        },
        "context" => %{"text" => "Your Acme Cloud verification code is 482910."}
      })

    assert %{"code" => "482910", "service" => "Acme Cloud"} ==
             ProactiveOtpFastPath.verification_code_payload(
               matter,
               "Acme Cloud 验证码：482910。如果不是你本人操作，请忽略并检查账号安全。"
             )

    # When no sender exists and title contains the code, omit service so it never leaks plaintext code.
    no_sender =
      fresh_mail(%{
        "title" => "Verification code 482910",
        "context" => %{"text" => "Your verification code is 482910."}
      })

    payload =
      ProactiveOtpFastPath.verification_code_payload(
        no_sender,
        "Your verification code is 482910."
      )

    assert payload == %{"code" => "482910"}

    # Fail-closed when code is missing from text or ambiguous.
    assert is_nil(ProactiveOtpFastPath.verification_code_payload(matter, "No code here."))

    ambiguous =
      put_in(matter, ["context", "text"], "Verification code: 482910\nBackup code: 112233")

    assert is_nil(ProactiveOtpFastPath.verification_code_payload(ambiguous, "482910"))
  end

  test "encoded source targets cannot open protocol markers or hide verification chips" do
    body = "Your verification code is 482910."
    item = fresh_mail(%{"title" => body})

    for {path, encoded} <- [
          {"[[comma-protocol]]", "%5B%5Bcomma-protocol%5D%5D"},
          {"```comma:meta", "%60%60%60comma:meta"}
        ] do
      url = "https://s/" <> path
      linked = CommaWeb.Proactive.inline_source_link(body, url, "en", "482910")
      assert linked == "#{body} [Original email](https://s/#{encoded})"
      assert %{"code" => "482910"} = ProactiveOtpFastPath.verification_code_payload(item, linked)
      assert CommaWeb.Proactive.inline_source_link(linked, url, "en") == linked

      assert CommaWeb.Proactive.inline_source_link(linked, "https://s/" <> encoded, "en") ==
               linked
    end
  end

  test "code detection ignores the link target even when it contains the same token" do
    url = "https://mail.example.com/4756CF"
    body = "Your Nexitally verification code is 4756CF."
    item = fresh_mail(%{"excerpt" => body})
    text = CommaWeb.Proactive.inline_source_link(body, url, "en")

    assert text == "#{body} [Original email](#{url})"
    assert SalixIM.ConversationMessage.contains_verification_code?(text, "4756CF")
    assert %{"code" => "4756CF"} = ProactiveOtpFastPath.verification_code_payload(item, text)

    link_only = CommaWeb.Proactive.inline_source_link("Use the login link.", url, "en")
    assert link_only == "Use the login link. [Original email](#{url})"
    refute SalixIM.ConversationMessage.contains_verification_code?(link_only, "4756CF")
    assert is_nil(ProactiveOtpFastPath.verification_code_payload(item, link_only))
  end

  test "the email link leaves segmented and repeated codes copyable" do
    url = "https://s"

    for {code, written} <- [
          {"CODE1234", "CODE-1234"},
          {"123CODE", "123 CODE"},
          {"A123BC", "A123 BC"}
        ] do
      body = "#{written} / #{written} verification code"
      item = fresh_mail(%{"title" => "Verification code: #{code}"})
      linked = CommaWeb.Proactive.inline_source_link(body, url, "en", code)
      assert linked == body <> " [Original email](#{url})"
      assert %{"code" => ^code} = ProactiveOtpFastPath.verification_code_payload(item, linked)
    end
  end

  test "the original email label follows the locale and never replaces the code" do
    url = "https://mail.example.com/inbox/msg-1"

    assert CommaWeb.Proactive.inline_source_link("Acme Cloud 验证码：482910。", url, "zh-CN") ==
             "Acme Cloud 验证码：482910。 [原邮件](#{url})"

    assert CommaWeb.Proactive.inline_source_link("Your code is 482910.", url, nil) ==
             "Your code is 482910. [Original email](#{url})"

    # Already present in body -> no duplicate
    existing = "Your code is 482910. [Original email](#{url})"
    assert CommaWeb.Proactive.inline_source_link(existing, url, "en") == existing

    # Invalid or missing URL -> unchanged
    assert CommaWeb.Proactive.inline_source_link("Code 482910.", "javascript:alert(1)", "en") ==
             "Code 482910."

    assert CommaWeb.Proactive.inline_source_link("Code 482910.", "", "zh-CN") == "Code 482910."
    assert CommaWeb.Proactive.inline_source_link("Code 482910.", nil, "zh-CN") == "Code 482910."
  end
end
