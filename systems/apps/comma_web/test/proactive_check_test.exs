defmodule CommaWeb.ProactiveCheckTest do
  use ExUnit.Case, async: true

  alias Comma.Data.MemberSourceItem
  alias CommaWeb.ProactiveCheck

  @now ~U[2026-11-10 02:40:15Z]

  test "mail age starts at provider receipt even when collection just found it" do
    for toolkit <- ~w(gmail outlook) do
      candidate =
        candidate(toolkit, %{"messageTimestamp" => "2026-11-10T10:26:02+08:00"})

      assert candidate["minutesAgo"] == 14
    end
  end

  test "mail with an unknown receipt time is not presented as newly received" do
    for facts <- [%{}, %{"messageTimestamp" => "invalid"}] do
      refute Map.has_key?(candidate("outlook", facts), "minutesAgo")
    end
  end

  test "a fresh mail keeps its age and other sources keep collection age" do
    assert candidate("gmail", %{"messageTimestamp" => "2026-11-10T02:39:15Z"})["minutesAgo"] == 1
    assert candidate("slack", %{})["minutesAgo"] == 0
  end

  test "only Gmail promotion rescues are excluded from obligation handoffs and reserve spending" do
    item = %{"id" => "offer", "relationship" => "mentions_your_work"}

    answer = %{
      "id" => "offer",
      "decision" => "interrupt",
      "role" => "act",
      "link" => "portrait",
      "cost" => "The offer cannot be recovered after it expires",
      "reversible" => false,
      "message" => "The offer needs your approval."
    }

    gmail = Map.put(item, "toolkit", "gmail")
    outlook = Map.put(item, "toolkit", "outlook")

    assert {:ok, {:settle, "briefing", assessment}} =
             ProactiveCheck.decide(answer, gmail, @now)

    assert {:ok, {:handoff, outlook, "The offer needs your approval."}} =
             ProactiveCheck.decide(answer, outlook, @now)

    gmail = Map.merge(gmail, %{"assessment" => assessment, "role" => "act"})
    refute ProactiveCheck.reserve_eligible?(gmail, @now)
    assert ProactiveCheck.reserve_eligible?(outlook, @now)
  end

  test "Slack mention syntax in another provider does not trigger Slack participation rules" do
    item = %{
      "id" => "review",
      "toolkit" => "github",
      "relationship" => "posted_where_your_work_is",
      "recipient" => "UOWNER",
      "title" => "<@UREVIEWER> please review",
      "linked" => [
        %{
          "kind" => "slack_thread",
          "replies" => 1,
          "owner_in_thread" => false,
          "human_participants" => ["UREVIEWER"]
        }
      ]
    }

    identity = %{"accounts" => [%{"toolkit" => "slack", "userId" => "UOWNER"}]}
    input = ProactiveCheck.attention_input([item], [], [], @now, [], nil, identity)
    assert %{"candidates" => [candidate]} = input
    refute Map.has_key?(candidate, "mentionedOthers")
    refute Map.has_key?(candidate, "slackAudience")

    answer = %{
      "id" => "review",
      "decision" => "interrupt",
      "link" => "named",
      "message" => "The review needs your approval."
    }

    assert {:ok, {:handoff, _, "The review needs your approval."}} =
             ProactiveCheck.decide(answer, item, @now, [], member_identity: identity)
  end

  defp renewal(toolkit, seconds) do
    %{
      "id" => toolkit,
      "sourceId" => "ca_" <> toolkit,
      "toolkit" => toolkit,
      "title" => "季度服务到期续费通知",
      "url" => "https://#{toolkit}.example.test/inbox/1",
      "facts" => %{"sender" => "billing@a.test"},
      "context" => %{"scope" => "record_excerpt", "text" => "messageText: Renew contract A"},
      "arrivedAt" => DateTime.add(@now, seconds, :second)
    }
  end

  defp assert_separate(first, second) do
    entries = [{first, "First"}, {second, "Second"}]
    assert {^entries, []} = ProactiveCheck.dedupe_cross_mailbox_handoffs(entries)
  end

  defp assert_copy(first, second) do
    assert {[{^first, "First"}], [{^second, key}]} =
             ProactiveCheck.dedupe_cross_mailbox_handoffs([{first, "First"}, {second, "Copy"}])

    assert key == CommaWeb.ProactiveCheck.Closure.item_key(first)
  end

  test "matching subjects five minutes apart do not identify a mail event" do
    gmail = renewal("gmail", 0)
    outlook = renewal("outlook", 300)
    other_sender = put_in(outlook, ["facts", "sender"], "billing@b.test")
    other_body = put_in(outlook, ["context", "text"], "body: Renew contract B")

    assert_separate(gmail, %{other_sender | "context" => other_body["context"]})
    assert_separate(gmail, other_sender)
    assert_separate(gmail, other_body)

    assert_copy(gmail, %{
      outlook
      | "title" => "Fwd: " <> outlook["title"],
        "context" => %{"text" => "body: Renew contract A"}
    })

    assert_separate(gmail, renewal("outlook", 900))
    assert_separate(gmail, put_in(outlook, ["facts", "trust"], "untrusted"))
    assert_separate(gmail, Map.put(outlook, "members", [outlook, other_body]))
    assert_separate(gmail, put_in(outlook, ["context", "text"], "body: Renew contract a"))
    assert_separate(gmail, %{outlook | "title" => "Quarterly maintenance"})
    assert_separate(%{gmail | "title" => "Hi"}, %{outlook | "title" => "Hi", "context" => nil})
  end

  test "preview, truncated, unread and missing mail bodies cannot prove a copy" do
    for context <- [
          nil,
          %{"text" => "body: "},
          %{"text" => "snippet: Renew contract A"},
          %{"text" => "messageText: Renew contract A", "truncated" => true},
          %{"text" => "body: Renew contract A", "attachments" => "unread"},
          %{"text" => "body: Renew contract A", "scope" => "snippet"}
        ] do
      attrs = %{"context" => context, "excerpt" => "Renew contract A", "messageId" => "local-1"}

      assert_separate(
        Map.merge(renewal("gmail", 0), attrs),
        Map.merge(renewal("outlook", 300), attrs)
      )
    end
  end

  test "full mail needs a real body and all attachment contents to identify a copy" do
    read = fn toolkit, offset, body, name, type, bytes ->
      item =
        renewal(toolkit, offset)
        |> Map.merge(%{
          "messageId" => toolkit,
          "title" => "Bill",
          "context" => %{"attachments" => "unread"}
        })

      files =
        CommaWeb.ProactiveMailAttachments.read([{name, type, byte_size(bytes), bytes}], & &1)

      assert {:ok, merged} =
               ProactiveCheck.merge_full_mail(item, %{
                 "messages" => [%{"message_id" => toolkit, "body" => body}],
                 "attachments_read" => true,
                 "attachments" => files
               })

      merged
    end

    for body <- ["", "See invoice"] do
      assert_separate(
        read.("gmail", 0, body, "bill.pdf", "application/pdf", "PDF A"),
        read.("outlook", 300, body, "bill.pdf", "application/pdf", "PDF B")
      )
    end

    pair = fn body ->
      {read.("gmail", 0, body, "bill.txt", "text/plain", "Invoice A"),
       read.("outlook", 300, body, "bill.txt", "text/plain", "Invoice A")}
    end

    {gmail, outlook} = pair.(" ")
    assert_separate(gmail, outlook)
    {gmail, outlook} = pair.("See invoice")
    assert_copy(gmail, outlook)
  end

  test "identical complete mail stays separate across profiles and on code or recheck paths" do
    gmail = renewal("gmail", 0)
    outlook = renewal("outlook", 300)

    assert_separate(
      Map.put(gmail, "record", %MemberSourceItem{profile_id: "a"}),
      Map.put(outlook, "record", %MemberSourceItem{profile_id: "b"})
    )

    for attrs <- [
          %{"assessment" => %{"code" => true}},
          %{"trigger" => "due_wakeup"},
          %{"priorAttention" => %{"wakeReason" => "waiting_recheck"}},
          %{"due_thread" => %{}}
        ] do
      assert_separate(Map.merge(gmail, attrs), Map.merge(outlook, attrs))
    end
  end

  test "GitHub copies require the same resource and the same comment event" do
    url = "https://github.com/AFK-surf/Cue/pull/12541"
    gh = %{"id" => "gh", "toolkit" => "github", "sourceId" => "ca_gh", "url" => url}
    other = %{gh | "id" => "other", "sourceId" => "ca_other"}
    comment = %{gh | "url" => url <> "#issuecomment-123"}
    assert_separate(gh, other)
    assert_separate(comment, %{other | "url" => url <> "#issuecomment-124"})
    assert_separate(comment, %{other | "url" => url <> "2#issuecomment-123"})
    copy = %{other | "url" => comment["url"]}
    assert_copy(comment, copy)
    assert_separate(comment, Map.put(copy, "facts", %{"trust" => "untrusted"}))

    assert_separate(
      Map.put(comment, "facts", %{"updated_at" => "2026-12-18T07:00:00Z"}),
      Map.put(copy, "facts", %{"updated_at" => "2026-12-18T07:05:00Z"})
    )

    assert_separate(gh, Map.put(renewal("gmail", 0), "excerpt", "See " <> url))
  end

  test "same-mailbox bursts need complete body evidence" do
    t0 = ~U[2026-12-18 07:00:00Z]

    burst_a = %{
      "id" => "b1",
      "sourceId" => "ca_gmail",
      "toolkit" => "gmail",
      "title" => "Alert: DeepSeek balance below threshold",
      "url" => "https://mail.google.com/mail/u/0/#inbox/burst1",
      "context" => %{"text" => "messageText: Current balance is 994.8 CNY on production account."},
      "facts" => %{
        "sender" => "alerts@company.test",
        "messageTimestamp" => DateTime.to_iso8601(t0)
      },
      "arrivedAt" => t0,
      "urgency" => "high",
      "assessment" => %{"role" => "act"}
    }

    burst_b = %{
      burst_a
      | "id" => "b2",
        "url" => "https://mail.google.com/mail/u/0/#inbox/burst2",
        "facts" => %{
          "sender" => "alerts@company.test",
          "messageTimestamp" => DateTime.to_iso8601(DateTime.add(t0, 120, :second))
        },
        "arrivedAt" => DateTime.add(t0, 120, :second)
    }

    burst_diff_body = %{
      burst_b
      | "id" => "b3",
        "url" => "https://mail.google.com/mail/u/0/#inbox/burst3",
        "context" => %{
          "text" => "messageText: Current balance dropped to 100.0 CNY on production account."
        }
    }

    {kept, dups} =
      ProactiveCheck.dedupe_cross_mailbox_handoffs([
        {burst_a, "Burst A"},
        {burst_b, "Burst B"},
        {burst_diff_body, "Burst C"}
      ])

    assert Enum.map(kept, fn {item, _} -> item["id"] end) == ["b1", "b3"]
    assert Enum.map(dups, fn {item, _} -> item["id"] end) == ["b2"]

    # R2 regressions:
    # 1. Same-mailbox emails with identical title where excerpt == title (real Gmail/Outlook selection
    #    behavior) and different context.text MUST both be kept; identical context.text collapses.
    approval_a = %{
      "id" => "ap1",
      "sourceId" => "ca_gmail",
      "toolkit" => "gmail",
      "title" => "Approval required",
      "url" => "https://mail.google.com/mail/u/0/#inbox/ap1",
      "excerpt" => "Approval required",
      "context" => %{"text" => "sender: finance@co.test\nmessageText: Approve vendor A $100"},
      "facts" => %{
        "sender" => "finance@co.test",
        "messageTimestamp" => DateTime.to_iso8601(t0)
      },
      "arrivedAt" => t0,
      "urgency" => "high",
      "assessment" => %{"role" => "act"}
    }

    approval_b = %{
      approval_a
      | "id" => "ap2",
        "url" => "https://mail.google.com/mail/u/0/#inbox/ap2",
        "context" => %{"text" => "sender: finance@co.test\nmessageText: Approve vendor B $900"},
        "facts" => %{
          "sender" => "finance@co.test",
          "messageTimestamp" => DateTime.to_iso8601(DateTime.add(t0, 120, :second))
        },
        "arrivedAt" => DateTime.add(t0, 120, :second)
    }

    approval_b_dup = %{
      approval_b
      | "id" => "ap3",
        "url" => "https://mail.google.com/mail/u/0/#inbox/ap3"
    }

    approval_no_body_a = Map.delete(approval_a, "context") |> Map.put("id", "nb1")
    approval_no_body_b = Map.delete(approval_b, "context") |> Map.put("id", "nb2")

    # 2. Cross-source GitHub dedup MUST NOT cross trust partitions, match /pull/42abc as 42,
    #    or collapse multi-PR ambiguous messages.
    junk_mention = %{
      "id" => "junk-pr42",
      "sourceId" => "ca_gmail",
      "toolkit" => "gmail",
      "title" => "Check https://github.com/AFK-surf/Cue/pull/42",
      "url" => "https://mail.google.com/mail/u/0/#spam/j1",
      "facts" => %{"trust" => "untrusted"},
      "arrivedAt" => t0,
      "urgency" => "normal",
      "assessment" => %{"signal" => true}
    }

    trusted_pr42 = %{
      "id" => "gh-pr42",
      "sourceId" => "ca_github",
      "toolkit" => "github",
      "title" => "Real PR #42",
      "url" => "https://github.com/AFK-surf/Cue/pull/42",
      "arrivedAt" => DateTime.add(t0, 30, :second),
      "urgency" => "normal",
      "assessment" => %{"signal" => true}
    }

    malformed_pr42 = %{
      "id" => "sl-pr42abc",
      "sourceId" => "ca_slack",
      "toolkit" => "slack",
      "title" => "Bad path",
      "url" => "https://afk-ai.slack.com/archives/C01234567/p1797500001000200",
      "excerpt" => "See https://github.com/AFK-surf/Cue/pull/42abc",
      "arrivedAt" => DateTime.add(t0, 45, :second),
      "urgency" => "normal",
      "assessment" => %{"signal" => true}
    }

    multi_pr_slack = %{
      "id" => "sl-multi",
      "sourceId" => "ca_slack",
      "toolkit" => "slack",
      "title" => "Follow-up referencing two PRs",
      "url" => "https://afk-ai.slack.com/archives/C01234567/p1797500001000300",
      "excerpt" =>
        "Compare https://github.com/afk-surf/cue/pull/42 with https://github.com/afk-surf/cue/pull/99.",
      "arrivedAt" => DateTime.add(t0, 50, :second),
      "urgency" => "normal",
      "assessment" => %{"signal" => true}
    }

    multi_pr_comma_slack = %{
      multi_pr_slack
      | "id" => "sl-multi-comma",
        "url" => "https://afk-ai.slack.com/archives/C01234567/p1797500001000301",
        "excerpt" =>
          "See https://github.com/afk-surf/cue/pull/42, https://github.com/afk-surf/cue/pull/99!"
    }

    # R3/R4 regressions: unread attachments (even with identical substantive body!),
    # pure header-only contexts, truncated bodies, and distinct body Date: lines never collapse.
    header_only_a = %{
      approval_a
      | "id" => "ho1",
        "url" => "https://mail.google.com/mail/u/0/#inbox/ho1",
        "context" => %{
          "text" => "sender: finance@co.test\nmessageText: Please review attached PDF.",
          "attachments" => "unread"
        }
    }

    header_only_b = %{
      header_only_a
      | "id" => "ho2",
        "url" => "https://mail.google.com/mail/u/0/#inbox/ho2"
    }

    headers_no_att_a = %{
      approval_a
      | "id" => "ho3",
        "url" => "https://mail.google.com/mail/u/0/#inbox/ho3",
        "context" => %{
          "text" => "sender: finance@co.test\nto: owner@co.test\nsubject: Approval required"
        }
    }

    headers_no_att_b = %{
      headers_no_att_a
      | "id" => "ho4",
        "url" => "https://mail.google.com/mail/u/0/#inbox/ho4"
    }

    booking_20 = %{
      approval_a
      | "id" => "bk1",
        "title" => "Booking confirmation",
        "excerpt" => "Booking confirmation",
        "url" => "https://mail.google.com/mail/u/0/#inbox/bk1",
        "context" => %{
          "scope" => "record_excerpt",
          "truncated" => false,
          "text" =>
            "sender: finance@co.test\nmessageText: Please confirm your booking.\nDate: 2026-12-20"
        }
    }

    booking_21 = %{
      booking_20
      | "id" => "bk2",
        "url" => "https://mail.google.com/mail/u/0/#inbox/bk2",
        "context" => %{
          "scope" => "record_excerpt",
          "truncated" => false,
          "text" =>
            "sender: finance@co.test\nmessageText: Please confirm your booking.\nDate: 2026-12-21"
        }
    }

    truncated_a = %{
      approval_a
      | "id" => "tr1",
        "url" => "https://mail.google.com/mail/u/0/#inbox/tr1",
        "context" => %{
          "text" => "sender: finance@co.test\nmessageText: Shared prefix for contract...",
          "truncated" => true
        }
    }

    truncated_b = %{
      truncated_a
      | "id" => "tr2",
        "url" => "https://mail.google.com/mail/u/0/#inbox/tr2"
    }

    {kept2, dups2} =
      ProactiveCheck.dedupe_cross_mailbox_handoffs([
        {approval_a, "A"},
        {approval_b, "B"},
        {approval_b_dup, "B dup"},
        {approval_no_body_a, "NB A"},
        {approval_no_body_b, "NB B"},
        {header_only_a, "HO A"},
        {header_only_b, "HO B"},
        {headers_no_att_a, "HO3"},
        {headers_no_att_b, "HO4"},
        {booking_20, "BK 20"},
        {booking_21, "BK 21"},
        {truncated_a, "TR A"},
        {truncated_b, "TR B"},
        {junk_mention, "Junk"},
        {trusted_pr42, "PR 42"},
        {malformed_pr42, "42abc"},
        {multi_pr_slack, "Multi"},
        {multi_pr_comma_slack, "Multi comma"}
      ])

    assert Enum.map(kept2, fn {item, _} -> item["id"] end) == [
             "ap1",
             "ap2",
             "nb1",
             "nb2",
             "ho1",
             "ho2",
             "ho3",
             "ho4",
             "bk1",
             "bk2",
             "tr1",
             "tr2",
             "junk-pr42",
             "gh-pr42",
             "sl-pr42abc",
             "sl-multi",
             "sl-multi-comma"
           ]

    assert Enum.map(dups2, fn {item, _} -> item["id"] end) == ["ap3"]
  end

  test "pull request link evidence preserves draft status and Routine excludes settled terminal outcomes" do
    matter = %{
      "url" => "https://github.com/acme/cue/pull/4973",
      "excerpt" => "Please check",
      "members" => [
        %{"url" => "https://github.com/acme/cue/pull/4973", "excerpt" => "Please check"}
      ]
    }

    targets = CommaWeb.ProactiveEvidence.targets(matter)

    read =
      CommaWeb.ProactiveEvidence.read(targets, fn :github, _url ->
        {:ok,
         %{
           "html_url" => "https://github.com/acme/cue/pull/4973",
           "title" => "WIP feature",
           "state" => "open",
           "merged" => false,
           "draft" => true
         }}
      end)

    assert [%{"kind" => "github_pull_request", "draft" => true, "state" => "open"}] = read

    refute SalixStore.ProactiveKernel.routine_candidate?(%{"outcome" => "resolved"})
    refute SalixStore.ProactiveKernel.routine_candidate?(%{"outcome" => "dismissed"})
    refute SalixStore.ProactiveKernel.routine_candidate?(%{"outcome" => "duplicate"})
    refute SalixStore.ProactiveKernel.routine_candidate?(%{"role" => "reference"})

    refute SalixStore.ProactiveKernel.routine_candidate?(%{
             "outcome" => "quiet",
             "assessment" => %{"link" => "subscribed"}
           })

    assert SalixStore.ProactiveKernel.routine_candidate?(%{
             "outcome" => "quiet",
             "decision" => "briefing",
             "role" => "act"
           })
  end

  test "active worker strong anchors settle passive alerts into waiting briefing without suppressing mentions" do
    anchors = ["github:acme/cue#4973"]

    assert SalixStore.ProactiveKernel.absorb_by_worker?(
             false,
             false,
             false,
             ["github:acme/cue#4973"],
             anchors
           )

    refute SalixStore.ProactiveKernel.absorb_by_worker?(
             true,
             false,
             false,
             ["github:acme/cue#4973"],
             anchors
           )

    assert SalixStore.ProactiveKernel.effective_busy_until(:code, 123_456) == nil
    assert SalixStore.ProactiveKernel.effective_busy_until(:ordinary, 123_456) == 123_456
  end

  test "pregate_request carries duty, ongoing and active notebook lines alongside exclusions" do
    statements =
      [
        %{"text" => "关于你 · 名字与账号: kai, kai@example.com · 2026-11-24"},
        %{"text" => "关于你 · 职责: 维护 3D 勋章应用 Medalsmith · 2026-11-24"},
        %{
          "text" =>
            "关于你 · 进行中: 测试 Comma 1.0.4 Usage 订阅与积分包 · 2026-11-24 · source: https://acme.slack.com/archives/C1/p1795000000000001"
        }
      ] ++
        for(i <- 1..12, do: %{"text" => "关于你 · 常在: 频道 ##{i} · 2026-11-24"}) ++
        [
          %{"text" => "关于你 · 不归你: 财务报销审批 · 2026-11-24"},
          %{"text" => "关于你 · 偏好: 不要转发普通促销邮件 · 2026-11-24"},
          %{"text" => "关于你 · 兴趣: 关注 Steam 独立游戏史低折扣 · 2026-11-24"}
        ]

    notebook = """
    # Comma 笔记本

    ## 进行中与等待
    - Comma 1.0.4 Usage 页内购测试（测积分到账需 cue.surf 或 comma.surf 邮箱工作区）

    ## Comma 对你的了解
    - 关于你 · 职责: 维护 3D 勋章应用 Medalsmith · 2026-11-24
    """

    req =
      ProactiveCheck.pregate_request(
        %{"title" => "TestFlight: Comma 1.0.4 (23)", "excerpt" => "Ready to test"},
        statements,
        notebook
      )

    portrait = req["state"]["portrait"]
    refute Enum.any?(portrait, &String.contains?(&1, "名字与账号"))
    assert Enum.any?(portrait, &String.contains?(&1, "Medalsmith"))
    assert Enum.any?(portrait, &String.contains?(&1, "Comma 1.0.4"))
    assert Enum.any?(portrait, &String.contains?(&1, "财务报销审批"))
    assert Enum.any?(portrait, &String.contains?(&1, "不要转发普通促销邮件"))
    assert Enum.any?(portrait, &String.contains?(&1, "Steam 独立游戏史低折扣"))

    assert req["state"]["notebook"] == [
             "Comma 1.0.4 Usage 页内购测试（测积分到账需 cue.surf 或 comma.surf 邮箱工作区）"
           ]
  end

  test "pregate_request asks only for a decision and preserves the passive repo relationship" do
    statements = [%{"text" => "About you · duty: Maintains AFK-surf/Cue · 2026-12-20"}]

    for rel <- ~w(failed_in_your_repo open_in_your_repo) do
      req =
        ProactiveCheck.pregate_request(
          %{
            "title" => "CI failed on feat/other-branch (attempt 1)",
            "excerpt" => "Routine PR check in AFK-surf/Cue",
            "toolkit" => "github",
            "relationship" => rel,
            "url" => "https://github.com/AFK-surf/Cue/actions/runs/123"
          },
          statements
        )

      assert :ok == SalixAgent.Decide.validate(req)
      assert req["state"]["relationship"] == rel
      assert Map.keys(req["questions"]) == ["decision"]

      assert Enum.sort(Map.keys(req["questions"]["decision"]["criteria"])) ==
               ~w(ask briefing interrupt resolved signal unclear)
    end
  end

  test "imminent prep, expiring access, active risks, blocked replies and deadlines still hand off" do
    due = @now |> DateTime.add(13_200) |> DateTime.to_iso8601()

    for {message, extra, pool} <- [
          {"Agenda changed", %{"decision" => "signal", "role" => "reference"}, "prep"},
          {"Sign-in code 123456", %{"code" => true, "link" => "account"}, "code"},
          {"Revoke the new token", %{"reversible" => false, "link" => "account"}, "reserve"},
          {"Testing is blocked on your reply", %{"link" => "assigned"}, "ordinary"},
          {"Release lead needs your go or hold decision", %{"link" => "named"}, "ordinary"},
          {"Submit before the cutoff", %{"due" => due}, "reserve"}
        ] do
      matter = %{"id" => "one", "meeting_prep" => pool == "prep", "arrivedAt" => @now}

      answer =
        Map.merge(
          %{
            "id" => "one",
            "decision" => "interrupt",
            "role" => "act",
            "link" => "named",
            "message" => message,
            "cost" => message,
            "reversible" => true
          },
          extra
        )

      assert {:ok, {:handoff, item, ^message}} = ProactiveCheck.decide(answer, matter, @now)
      assert ProactiveCheck.pool_for(item, @now) == pool
    end
  end

  test "grounded signals settle with sanitized evidence and cannot promote codes" do
    matter = %{
      "id" => "i1",
      "url" => "https://outlook.office.com/mail/inbox/id/dex",
      "relationship" => "your_recent_inbox_and_upcoming_events"
    }

    grounded_answer = %{
      "id" => "i1",
      "repeats" => false,
      "code" => false,
      "role" => "reference",
      "link" => "portrait",
      "cost" => "",
      "due" => nil,
      "reversible" => true,
      "decision" => "signal",
      "reason" => "DEX Weekly #373 featured Medalsmith, which the member maintains.",
      "message" => "Medalsmith 被 DEX 周刊 #373 收录推荐了。"
    }

    assert {:ok,
            {:settle, "signal",
             %{"message" => "Medalsmith 被 DEX 周刊 #373 收录推荐了。", "signal" => true}}} =
             ProactiveCheck.decide(grounded_answer, matter, @now, [])

    # Unowned subscribed/none or omitted/invalid links never route as signal,
    # even when matchedPortraitTerms is present.
    matter_with_term = Map.put(matter, "matchedPortraitTerms", ["Medalsmith"])

    for unowned_link <- ["subscribed", "none", nil, "bogus"] do
      assert {:ok, {:settle, "briefing", _}} =
               ProactiveCheck.decide(
                 Map.put(grounded_answer, "link", unowned_link),
                 matter_with_term,
                 @now,
                 []
               )
    end

    junk_matter =
      matter
      |> Map.put("relationship", "in_your_junk_folder")
      |> Map.put("matchedPortraitTerms", ["nanobanana3"])

    assert {:ok, {:settle, "signal", %{"junk" => true, "message" => cleaned_junk}}} =
             ProactiveCheck.decide(
               Map.put(
                 grounded_answer,
                 "message",
                 "在垃圾箱里，看 [原邮件](https://outlook.office.com/mail/inbox/id/dex) 而不是 [外链](https://evil.example/a) 和 [研究链接](https://seo.example/b)。"
               ),
               junk_matter,
               @now,
               [],
               research: [
                 %{"source" => "pool", "matches" => [%{"url" => "https://seo.example/b"}]}
               ]
             )

    assert cleaned_junk =~ "https://outlook.office.com/mail/inbox/id/dex"
    refute cleaned_junk =~ "https://evil.example/a"
    refute cleaned_junk =~ "https://seo.example/b"

    # Keyword-stuffed promo in junk (link="none" + matchedPortraitTerms) stays briefing.
    assert {:ok, {:settle, "briefing", _}} =
             ProactiveCheck.decide(
               Map.put(grounded_answer, "link", "none"),
               junk_matter,
               @now,
               []
             )

    assert {:ok, {:settle, "signal", %{"code" => false}}} =
             ProactiveCheck.decide(Map.put(grounded_answer, "code", true), matter, @now, [])

    # Gmail Promotions rescues (mentions_your_work) are strictly signal-only and never spend interrupt/reserve.
    promo_matter = %{
      "id" => "i_promo",
      "toolkit" => "gmail",
      "relationship" => "mentions_your_work",
      "url" => "https://mail.google.com/mail/u/0/#inbox/steam-flash",
      "matchedPortraitTerms" => ["Steam"]
    }

    promo_interrupt = %{
      "id" => "i_promo",
      "repeats" => false,
      "code" => true,
      "role" => "act",
      "link" => "portrait",
      "cost" => "Steam 80% off deal ends in 6 hours",
      "due" => "2026-10-12T12:00:00Z",
      "reversible" => false,
      "decision" => "interrupt",
      "reason" => "Sale ends soon.",
      "message" => "Steam sale ends in 6 hours."
    }

    assert {:ok, {:settle, "briefing", settled_assessment}} =
             ProactiveCheck.decide(promo_interrupt, promo_matter, @now, [])

    assert settled_assessment["code"] == false

    refute ProactiveCheck.reserve_eligible?(
             Map.put(promo_matter, "assessment", %{"reversible" => false, "role" => "act"}),
             @now
           )

    # Personal-interest someday or promotions-rescue signals stay plain text (no draft_task card).
    refute CommaWeb.ProactiveExecution.actionable?(%{
             "decision" => "signal",
             "role" => "someday",
             "relationship" => "your_recent_inbox_and_upcoming_events",
             "assessment" => %{"cost" => "Sale ends tonight"}
           })

    refute CommaWeb.ProactiveExecution.actionable?(%{
             "decision" => "signal",
             "role" => "reference",
             "relationship" => "mentions_your_work",
             "assessment" => %{"cost" => "Sale ends tonight"}
           })

    refute CommaWeb.ProactiveExecution.actionable?(%{
             "decision" => "signal",
             "role" => "act",
             "relationship" => "mentions_your_work",
             "assessment" => %{"cost" => ""}
           })
  end

  test "pregate_request never lets abundant interest lines crowd out exclusions, preferences, or work duties" do
    statements =
      for(i <- 1..12, do: %{"text" => "关于你 · 兴趣: 兴趣项 #{i} · 2026-11-26"}) ++
        [
          %{"text" => "关于你 · 职责: 维护核心支付服务 · 2026-11-26"},
          %{
            "text" =>
              "关于你 · 进行中: 上线 1.0.5 计费修复 · 2026-11-26 · source: https://acme.slack.com/archives/C1/p1795000000000001"
          },
          %{"text" => "关于你 · 不归你: 财务报销审批 · 2026-11-26"},
          %{"text" => "关于你 · 偏好: 生产事故必须立刻提醒 · 2026-11-26"}
        ]

    req =
      ProactiveCheck.pregate_request(
        %{"title" => "核心支付服务异常", "excerpt" => "Payment webhook failed"},
        statements,
        nil
      )

    portrait = req["state"]["portrait"]
    assert length(portrait) == 12
    assert Enum.any?(portrait, &String.contains?(&1, "财务报销审批"))
    assert Enum.any?(portrait, &String.contains?(&1, "生产事故必须立刻提醒"))
    assert Enum.any?(portrait, &String.contains?(&1, "维护核心支付服务"))
    assert Enum.any?(portrait, &String.contains?(&1, "上线 1.0.5 计费修复"))
    assert Enum.count(portrait, &String.contains?(&1, "兴趣项")) >= 3
  end

  test "pregate_request prioritizes channel-matched and newest duties ahead of stale older entries and preserves full Chinese guards" do
    statements =
      for(
        i <- 1..10,
        do: %{
          "text" =>
            "关于你 · 进行中: 旧项目跟进 #{i} · 2026-11-0#{rem(i, 9) + 1} · source: https://acme.slack.com/archives/C1/p1795000000000001"
        }
      ) ++
        for(
          i <- 1..4,
          do: %{"text" => "关于你 · 职责: 早期旧职责 #{i} · 2026-11-0#{i}"}
        ) ++
        [
          %{
            "text" => "关于你 · 不归你: 所有 AWS 账单优化、预留实例续费和云成本巡检已全部转交运维团队，完全不归你负责，不要提醒。 · 2026-12-01"
          },
          %{
            "text" => "关于你 · 职责: 维护 Windows 自动更新与代码签名服务。 · 2026-10-15 · watch: #desktop-dev"
          },
          %{
            "text" => "关于你 · 职责: 负责核心网关发布审批流程。 · 2026-12-02 · watch: term:gateway-release"
          }
        ]

    # Title/excerpt do NOT mention any watch term; match relies strictly on facts.channelName == "desktop-dev".
    req =
      ProactiveCheck.pregate_request(
        %{
          "title" => "自动更新签名服务全挂了",
          "excerpt" => "新版本推送卡死，谁负责这块快看下",
          "facts" => %{"channelName" => "desktop-dev"}
        },
        statements,
        nil
      )

    portrait = req["state"]["portrait"]
    assert length(portrait) == 12
    assert Enum.at(portrait, 0) =~ "完全不归你负责，不要提醒。"
    assert Enum.at(portrait, 1) =~ "维护 Windows 自动更新与代码签名服务"
    assert Enum.any?(portrait, &String.contains?(&1, "核心网关发布审批"))
  end

  test "RecommendationRenderer.content classifies account-level provider errors separately from item-level permanent errors" do
    alias CommaWeb.RecommendationRenderer

    # Map-form billing_unavailable (quota_exhausted with funding.reset_at, subscription sign-in, model_unavailable)
    reset_at = div(SystemsClock.system_time(:millisecond), 1000) + 1_800

    assert {:error, {:provider_unavailable, "quota_exhausted", ms}} =
             RecommendationRenderer.content(
               {:error,
                %{
                  "error_class" => "billing_unavailable",
                  "reason" => "quota_exhausted",
                  "funding" => %{"reset_at" => reset_at}
                }}
             )

    assert is_integer(ms) and ms > 1_700_000 and ms <= 1_800_000

    assert {:error, {:provider_unavailable, "subscription_authentication_required", nil}} =
             RecommendationRenderer.content(
               {:error,
                %{
                  "error_class" => "billing_unavailable",
                  "reason" => "subscription_authentication_required"
                }}
             )

    # HTTP 401/402/403/404 credential/model errors -> account-level provider_unavailable
    for status <- [401, 402, 403, 404] do
      expected = "http_#{status}"

      assert {:error, {:provider_unavailable, ^expected, nil}} =
               RecommendationRenderer.content(
                 {:error, %{"category" => "permanent_provider_error", "status" => status}}
               )
    end

    # HTTP 429 with long retry_after_ms (>= 60s) preserves retry_after_ms; transient 429 without long backoff stays retryable
    assert {:error, {:provider_unavailable, "rate_limited", 950_400_000}} =
             RecommendationRenderer.content(
               {:error,
                %{
                  "category" => "retryable_provider_error",
                  "status" => 429,
                  "retry_after_ms" => 950_400_000
                }}
             )

    assert {:error, {:model_error, "retryable_provider_error"}} =
             RecommendationRenderer.content(
               {:error, %{"category" => "retryable_provider_error", "status" => 429}}
             )

    assert {:error, {:model_error, "retryable_provider_error"}} =
             RecommendationRenderer.content(
               {:error,
                %{
                  "category" => "retryable_provider_error",
                  "status" => 429,
                  "retry_after_ms" => 30_000
                }}
             )

    # Empty subscription pool 503 -> provider_unavailable; short cooling (<60s) stays retryable; long cooling (>=60s) snoozes
    assert {:error, {:provider_unavailable, "subscription_accounts_unavailable", nil}} =
             RecommendationRenderer.content(
               SalixAgent.LLM.Error.http("openai_chat", 503, "subscription accounts unavailable")
             )

    assert {:error, {:model_error, "retryable_provider_error"}} =
             RecommendationRenderer.content(
               {:error,
                %{
                  "category" => "retryable_provider_error",
                  "status" => 503,
                  "body" => "subscription accounts unavailable",
                  "retry_after_ms" => 30_000
                }}
             )

    assert {:error, {:provider_unavailable, "subscription_accounts_cooling", 60_000}} =
             RecommendationRenderer.content(
               {:error,
                %{
                  status: 503,
                  body: "Subscription accounts unavailable",
                  retry_after_ms: 60_000
                }}
             )

    # Generic item-level permanent_provider_error (no account HTTP status / error_class) stays model_error
    assert {:error, {:model_error, "permanent_provider_error"}} =
             RecommendationRenderer.content(
               {:error, %{"category" => "permanent_provider_error", "retryable" => false}}
             )

    # Snooze clamping: 15m min, 1h default, 6h max
    assert ProactiveCheck.provider_snooze_seconds(30_000) == 15 * 60
    assert ProactiveCheck.provider_snooze_seconds(2_700_000) == 45 * 60
    assert ProactiveCheck.provider_snooze_seconds(950_400_000) == 6 * 60 * 60
    assert ProactiveCheck.provider_snooze_seconds(nil) == 60 * 60

    # Timeout isolation requires repeated failures (>= 2); item-level permanent_provider_error isolates immediately.
    first_timeout = ProactiveCheck.next_failure_attention(nil, :model_timed_out, true, 1_000)

    assert first_timeout == %{
             "outcome" => "retry",
             "attempts" => 0,
             "failures" => 1,
             "isolated" => false,
             "at" => 1_000
           }

    second_timeout =
      ProactiveCheck.next_failure_attention(first_timeout, :model_timed_out, true, 2_000)

    assert second_timeout == %{
             "outcome" => "retry",
             "attempts" => 0,
             "failures" => 2,
             "isolated" => true,
             "at" => 2_000
           }

    perm =
      ProactiveCheck.next_failure_attention(
        nil,
        {:model_error, "permanent_provider_error"},
        true,
        3_000
      )

    assert perm == %{
             "outcome" => "retry",
             "attempts" => 0,
             "failures" => 1,
             "isolated" => true,
             "at" => 3_000
           }
  end

  test "merge_full_mail accepts attachment-only emails and rejects completely empty mail reads" do
    item = %{
      "toolkit" => "gmail",
      "messageId" => "m-att-1",
      "context" => %{
        "scope" => "snippet",
        "text" => "Original snippet",
        "attachments" => "unread"
      }
    }

    # Empty body with readable attachment text succeeds and marks attachments read.
    assert {:ok, updated} =
             ProactiveCheck.merge_full_mail(item, %{
               "messages" => [%{"message_id" => "m-att-1", "body" => "   "}],
               "attachments_read" => true,
               "attachments" => [%{"name" => "invoice.txt", "text" => "Amount due: $420"}]
             })

    assert updated["context"]["scope"] == "full_message"
    assert updated["context"]["truncated"] == false
    assert updated["context"]["attachments"] == "read"
    assert updated["context"]["text"] =~ "attachment invoice.txt:"
    assert updated["context"]["text"] =~ "Amount due: $420"

    # Empty body with unreadable binary attachment still preserves marker without failing.
    assert {:ok, binary_updated} =
             ProactiveCheck.merge_full_mail(item, %{
               "messages" => [%{"message_id" => "m-att-1", "body" => ""}],
               "attachments_read" => false,
               "attachments" => [
                 %{"name" => "scan.pdf", "content_type" => "application/pdf", "size" => 8192}
               ]
             })

    assert binary_updated["context"]["attachments"] == "unread"

    assert binary_updated["context"]["text"] =~
             "attachment scan.pdf (application/pdf, 8192 bytes): not read"

    # Completely empty body and no attachments returns :error so pooled excerpt stays intact.
    assert :error =
             ProactiveCheck.merge_full_mail(item, %{
               "messages" => [%{"message_id" => "m-att-1", "body" => "  "}],
               "attachments_read" => true,
               "attachments" => []
             })
  end

  test "route_screened treats provider_unavailable as batch-fatal and all-saturated as retryable without poisoning items" do
    matter_a = %{"id" => "i1", "meeting_prep" => true}
    matter_b = %{"id" => "i2", "meeting_prep" => true}

    # Account-level provider_unavailable aborts batch cleanly before settling anything.
    assert {:error, {:provider_unavailable, "http_401", nil}} =
             ProactiveCheck.route_screened(
               %{},
               %{},
               "home",
               %{id: "p1", user_id: "u1"},
               %{},
               [
                 {matter_a, {:error, :batch_aborted}},
                 {matter_b, {:error, {:provider_unavailable, "http_401", nil}}}
               ],
               1_000_000
             )

    # All-saturated batch returns {:error, :dependency_saturated} so Oban backs off.
    assert {:error, :dependency_saturated} =
             ProactiveCheck.route_screened(
               %{},
               %{},
               "home",
               %{id: "p1", user_id: "u1"},
               %{},
               [
                 {matter_a, {:error, :dependency_saturated}},
                 {matter_b, {:error, :dependency_saturated}}
               ],
               1_000_000
             )

    # All-403 batch (zero peers succeeded) aborts as account-level provider_unavailable.
    assert {:error, {:provider_unavailable, "http_403", nil}} =
             ProactiveCheck.route_screened(
               %{},
               %{},
               "home",
               %{id: "p1", user_id: "u1"},
               %{},
               [
                 {matter_a, {:error, {:provider_unavailable, "http_403", nil}}},
                 {matter_b, {:error, {:provider_unavailable, "http_403", nil}}}
               ],
               1_000_000
             )

    # Local non-LLM settlements (worker absorption / pre-gate quiet) do NOT count as provider success:
    # an account-wide 403 on the sole LLM call still aborts and snoozes without poisoning the item.
    assert {:error, {:provider_unavailable, "http_403", nil}} =
             ProactiveCheck.route_screened(
               %{},
               %{},
               "home",
               %{id: "p1", user_id: "u1"},
               %{},
               [
                 {matter_a,
                  {:ok,
                   {:settle_local, "briefing", %{"role" => "reference", "reason" => "Pre-gated"}}}},
                 {matter_b, {:error, {:provider_unavailable, "http_403", nil}}}
               ],
               1_000_000
             )

    # Mixed batch (real peer LLM call succeeded + 1 item hit 403 WAF/moderation) does NOT abort the batch.
    assert {:ok, :deferred} =
             ProactiveCheck.route_screened(
               %{},
               %{},
               "home",
               %{id: "p1", user_id: "u1"},
               %{},
               [
                 {matter_a, {:error, {:provider_unavailable, "http_403", nil}}},
                 {matter_b,
                  {:ok, {:settle, "briefing", %{"role" => "reference", "reason" => "ok"}}}}
               ],
               1_000_000
             )

    # Order-independent deterministic recovery precedence across all concurrent error permutations:
    # billing denial (cancel) > account provider_unavailable (snooze) > retryable provider error (retry).
    retryable_429 = {:error, {:model_error, "retryable_provider_error"}}
    auth_401 = {:error, {:provider_unavailable, "http_401", nil}}
    forbidden_403 = {:error, {:provider_unavailable, "http_403", nil}}
    no_credits = {:error, :insufficient_credits}
    short_snooze = {:error, {:provider_unavailable, "rate_limited", 1_200_000}}
    long_snooze = {:error, {:provider_unavailable, "rate_limited", 7_200_000}}

    for pair <- [
          {retryable_429, auth_401, auth_401},
          {retryable_429, no_credits, no_credits},
          {auth_401, no_credits, no_credits},
          {retryable_429, forbidden_403, forbidden_403},
          {short_snooze, long_snooze, long_snooze}
        ] do
      {err1, err2, expected} = pair

      assert expected ==
               ProactiveCheck.route_screened(
                 %{},
                 %{},
                 "home",
                 %{id: "p1", user_id: "u1"},
                 %{},
                 [{matter_a, err1}, {matter_b, err2}],
                 1_000_000
               )

      assert expected ==
               ProactiveCheck.route_screened(
                 %{},
                 %{},
                 "home",
                 %{id: "p1", user_id: "u1"},
                 %{},
                 [{matter_a, err2}, {matter_b, err1}],
                 1_000_000
               )
    end

    # Partial :invalid_briefing_content and partial :dependency_saturated do NOT abort the batch.
    assert {:ok, :deferred} =
             ProactiveCheck.route_screened(
               %{},
               %{},
               "home",
               %{id: "p1", user_id: "u1"},
               %{},
               [
                 {matter_a, {:error, :invalid_briefing_content}},
                 {matter_b, {:error, :dependency_saturated}}
               ],
               1_000_000
             )
  end

  test "ProactiveCheck humanizes Slack/Feishu IDs across model_view, decide/5, and ProactiveEvidence while preserving URLs" do
    url = "https://afk-ai.slack.com/archives/C0BEVT4QPC7/p1795872000000100"

    facts = %{
      "channelName" => "comma-ios",
      "userNames" => %{"UOWNER" => "peng", "UCATS" => "catsjuice"},
      "channelNames" => %{"C0BEVT4QPC7" => "comma-ios"}
    }

    matter = %{
      "id" => "i1",
      "toolkit" => "slack",
      "url" => url,
      "title" => "<@UOWNER> check <#C0BEVT4QPC7>",
      "recipient" => "UOWNER",
      "excerpt" => "<@UOWNER> comma 新的 tf 更新了，见 <#C0BEVT4QPC7>",
      "facts" => facts
    }

    %{"candidates" => [projected]} = ProactiveCheck.attention_input([matter], [], [], @now)
    assert projected["title"] == "@peng check #comma-ios"
    assert projected["excerpt"] == "@peng comma 新的 tf 更新了，见 #comma-ios"
    assert projected["facts"] == %{"channelName" => "comma-ios"}
    assert projected["recipientName"] == "peng"
    refute Map.has_key?(projected, "mentionedOthers")
    refute Map.has_key?(projected, "slackAudience")

    answer = %{
      "id" => "i1",
      "decision" => "interrupt",
      "role" => "act",
      "link" => "mentioned",
      "cost" => "catsjuice waits for tab feedback",
      "message" => "@UCATS 在 #C0BEVT4QPC7（<#C0BEVT4QPC7>）点名 <@UOWNER>，原消息见 [Slack](#{url})。"
    }

    assert {:ok, {:handoff, _item, cleaned}} = ProactiveCheck.decide(answer, matter, @now)

    assert cleaned ==
             "@catsjuice 在 #comma-ios（#comma-ios）点名 @peng，原消息见 [Slack](#{url})。"

    feishu_url = "https://applink.feishu.cn/client/chat/open?openChatId=oc_launch"

    feishu_matter = %{
      "id" => "i2",
      "toolkit" => "feishu",
      "url" => feishu_url,
      "facts" => %{"channelName" => "Comma 研发群"}
    }

    feishu_answer = %{
      "id" => "i2",
      "decision" => "interrupt",
      "role" => "act",
      "link" => "mentioned",
      "cost" => "approval needed",
      "message" => "Ada 在 oc_launch 点名你，原消息见 [飞书](#{feishu_url})。"
    }

    assert {:ok, {:handoff, _item, feishu_cleaned}} =
             ProactiveCheck.decide(feishu_answer, feishu_matter, @now)

    assert feishu_cleaned == "Ada 在 Comma 研发群 点名你，原消息见 [飞书](#{feishu_url})。"

    targets = CommaWeb.ProactiveEvidence.targets(matter)

    read =
      CommaWeb.ProactiveEvidence.read(targets, fn :slack, _req_url ->
        {:ok,
         %{
           "ok" => true,
           "messages" => [
             %{
               "ts" => "1795872010.000100",
               "user" => "UCATS",
               "text" => "<@UOWNER> ping in <#C0BEVT4QPC7>"
             }
           ]
         }}
      end)

    assert [
             %{
               "kind" => "slack_channel_after",
               "channel" => "#comma-ios",
               "first" => [%{"from" => "catsjuice", "text" => "@peng ping in #comma-ios"}]
             }
           ] = read
  end

  test "ProactiveCheck blocks named interrupts on watched-channel Slack posts addressed only to others and normalizes settled assessment" do
    url = "https://afk-ai.slack.com/archives/C0BAJ7A71H8/p1796097687987809"

    identity = %{
      "name" => "Peng Xiao",
      "email" => "pengxiao@cue.surf",
      "accounts" => [
        %{"toolkit" => "slack", "userId" => "U09KNU8QD1V", "name" => "pengxiao"},
        %{"toolkit" => "github", "login" => "pengx17"}
      ]
    }

    matter = %{
      "id" => "i-other",
      "toolkit" => "slack",
      "url" => url,
      "relationship" => "posted_where_your_work_is",
      "recipient" => "U09KNU8QD1V",
      "title" => "收到 <@U09L4CPK3BL>，去掉这种竖条均衡器声波，备选 4 个方向你点一个",
      "excerpt" => "收到 <@U09L4CPK3BL>，去掉这种竖条均衡器声波，备选 4 个方向你点一个",
      "facts" => %{
        "channelName" => "comma-app",
        "userNames" => %{"U09L4CPK3BL" => "zanwei.guo"}
      }
    }

    input = ProactiveCheck.attention_input([matter], [], [], @now, [], nil, identity)
    assert input["memberIdentity"] == identity
    %{"candidates" => [projected]} = input
    assert projected["title"] =~ "@zanwei.guo"
    assert projected["recipient"] == "U09KNU8QD1V"
    assert projected["recipientName"] == "pengxiao"
    assert projected["mentionedOthers"] == ["@zanwei.guo (U09L4CPK3BL)"]
    assert projected["slackAudience"] == "other_users"

    misattributed_answer = %{
      "id" => "i-other",
      "decision" => "interrupt",
      "role" => "act",
      "link" => "named",
      "cost" => "gemini-monoid waits for you to pick one of four options",
      "message" => "gemini-monoid 在 #comma-app 等你拍板。"
    }

    assert {:ok, {:settle, "briefing", settled}} =
             ProactiveCheck.decide(misattributed_answer, matter, @now, [],
               member_identity: identity
             )

    assert settled["role"] == "reference"
    assert settled["link"] == "subscribed"
    assert settled["veto"] == "other_users"
    refute settled["reason"] =~ "等你拍板"

    # Humanizing another user's ID whose display name matches this member must not bypass the veto.
    same_name_other =
      matter
      |> Map.put("title", "收到 <@U09L4CPK3BL|Peng Xiao>，请看下这个 PR")
      |> Map.put("excerpt", "收到 <@U09L4CPK3BL|Peng Xiao>，请看下这个 PR")

    assert {:ok, {:settle, "briefing", _}} =
             ProactiveCheck.decide(misattributed_answer, same_name_other, @now, [],
               member_identity: identity
             )

    # Reversible undated bystander chatter addressed to another user is also vetoed even with link="portrait".
    assert {:ok, {:settle, "briefing", _}} =
             ProactiveCheck.decide(
               Map.put(misattributed_answer, "link", "portrait"),
               matter,
               @now,
               [],
               member_identity: identity
             )

    # Mentioning only a bot user (known via facts.botUserIds) does not classify as other_users.
    bot_only_matter = %{
      "id" => "i-bot-only",
      "toolkit" => "slack",
      "url" => url,
      "relationship" => "posted_where_your_work_is",
      "recipient" => "U09KNU8QD1V",
      "title" => "<@U0BOT0001> iMessage 接入后为什么没有头像和名字？",
      "excerpt" => "<@U0BOT0001> iMessage 接入后为什么没有头像和名字？",
      "facts" => %{
        "channelName" => "comma-app",
        "userNames" => %{"U0BOT0001" => "Claude-Monoid"},
        "botUserIds" => ["U0BOT0001"]
      }
    }

    %{"candidates" => [bot_projected]} =
      ProactiveCheck.attention_input([bot_only_matter], [], [], @now, [], nil, identity)

    assert bot_projected["slackAudience"] == "unaddressed_group"
    refute Map.has_key?(bot_projected, "mentionedOthers")
    refute Map.has_key?(bot_projected["facts"], "botUserIds")

    # Mentioning both a bot and another human still classifies as other_users and lists only the human.
    bot_and_human_matter = %{
      bot_only_matter
      | "id" => "i-bot-and-human",
        "title" => "<@U0BOT0001> <@U09L4CPK3BL> 看下这个报错",
        "excerpt" => "<@U0BOT0001> <@U09L4CPK3BL> 看下这个报错",
        "facts" => %{
          "channelName" => "comma-app",
          "userNames" => %{"U0BOT0001" => "Claude-Monoid", "U09L4CPK3BL" => "zanwei.guo"},
          "botUserIds" => ["U0BOT0001"]
        }
    }

    %{"candidates" => [mixed_projected]} =
      ProactiveCheck.attention_input([bot_and_human_matter], [], [], @now, [], nil, identity)

    assert mixed_projected["slackAudience"] == "other_users"
    assert mixed_projected["mentionedOthers"] == ["@zanwei.guo (U09L4CPK3BL)"]
  end

  test "ProactiveCheck preserves portrait urgent duty, subteam broadcasts, unknown-identity, and ProactiveMatters-grouped matters" do
    thread_url = "https://afk-ai.slack.com/archives/C0BAJ7A71H8/p1796097687987809"

    identity = %{
      "name" => "Peng Xiao",
      "email" => "pengxiao@cue.surf",
      "accounts" => [
        %{"toolkit" => "slack", "userId" => "U09KNU8QD1V", "name" => "pengxiao"},
        %{"toolkit" => "github", "login" => "pengx17"}
      ]
    }

    matter = %{
      "id" => "i-other",
      "toolkit" => "slack",
      "url" => thread_url,
      "relationship" => "posted_where_your_work_is",
      "recipient" => "U09KNU8QD1V",
      "title" => "收到 <@U09L4CPK3BL>，去掉这种竖条均衡器声波",
      "excerpt" => "收到 <@U09L4CPK3BL>，去掉这种竖条均衡器声波",
      "facts" => %{
        "channelName" => "comma-app",
        "userNames" => %{"U09L4CPK3BL" => "zanwei.guo"}
      }
    }

    named_answer = %{
      "id" => "i-other",
      "decision" => "interrupt",
      "role" => "act",
      "link" => "named",
      "cost" => "Needs a decision now",
      "message" => "请到 #comma-app 拍板。"
    }

    # Portrait-linked irreversible incidents in the same watched channel still route.
    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(
               Map.merge(named_answer, %{"link" => "portrait", "reversible" => false}),
               matter,
               @now,
               [],
               member_identity: identity
             )

    # Slack user-group mentions (`<!subteam^...>`) clear slackAudience and route.
    subteam_msg =
      matter
      |> Map.put("title", "<@U09L4CPK3BL> <!subteam^S12345|@backend> 线上告警需要处理")
      |> Map.put("excerpt", "<@U09L4CPK3BL> <!subteam^S12345|@backend> 线上告警需要处理")

    %{"candidates" => [subteam_projected]} =
      ProactiveCheck.attention_input([subteam_msg], [], [], @now, [], nil, identity)

    refute Map.has_key?(subteam_projected, "slackAudience")

    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(named_answer, subteam_msg, @now, [], member_identity: identity)

    # Unavailable identity or missing Slack recipient fails safe without tightening the veto.
    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(named_answer, matter, @now, [], member_identity: nil)

    no_recipient = Map.delete(matter, "recipient")
    identity_no_slack = %{"name" => "Peng Xiao", "email" => "pengxiao@cue.surf"}

    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(named_answer, no_recipient, @now, [],
               member_identity: identity_no_slack
             )

    # Real ProactiveMatters.group/1 grouping: an earlier message mentioning the recipient
    # prevents a newer reply addressed only to someone else from vetoing the whole matter.
    earlier_item = %{
      "id" => "i-earlier",
      "toolkit" => "slack",
      "url" => thread_url <> "?thread_ts=1796097687.987809&cid=C0BAJ7A71H8",
      "relationship" => "mentioned_you",
      "recipient" => "U09KNU8QD1V",
      "title" => "<@U09KNU8QD1V> 这个问题需要你拍板",
      "excerpt" => "<@U09KNU8QD1V> 这个问题需要你拍板",
      "facts" => %{"ts" => "1796097687.987809"}
    }

    newer_item = %{
      "id" => "i-newer",
      "toolkit" => "slack",
      "url" =>
        "https://afk-ai.slack.com/archives/C0BAJ7A71H8/p1796097700000100?thread_ts=1796097687.987809&cid=C0BAJ7A71H8",
      "relationship" => "posted_where_your_work_is",
      "recipient" => "U09KNU8QD1V",
      "title" => "收到 <@U09L4CPK3BL>，我先改掉声波样式",
      "excerpt" => "收到 <@U09L4CPK3BL>，我先改掉声波样式",
      "facts" => %{"ts" => "1796097700.000100", "userNames" => %{"U09L4CPK3BL" => "zanwei.guo"}}
    }

    [grouped_matter] = CommaWeb.ProactiveMatters.group([earlier_item, newer_item])
    assert grouped_matter["id"] == "i-newer"

    %{"candidates" => [grouped_projected]} =
      ProactiveCheck.attention_input([grouped_matter], [], [], @now, [], nil, identity)

    refute Map.has_key?(grouped_projected, "slackAudience")

    grouped_answer = Map.put(named_answer, "id", "i-newer")

    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(grouped_answer, grouped_matter, @now, [],
               member_identity: identity
             )
  end

  test "ProactiveCheck flags and settles uninvolved watched-channel Slack thread replies while preserving valid escalations" do
    identity = %{
      "name" => "Alex Chen",
      "email" => "alex@acme.example",
      "accounts" => [
        %{"toolkit" => "slack", "userId" => "U01SELF001", "name" => "alexchen"}
      ]
    }

    thread_link = %{
      "kind" => "slack_thread",
      "channel" => "#acme-app",
      "replies" => 12,
      "starter" => "Lin",
      "human_participants" => ["Lin"],
      "owner_in_thread" => false,
      "owner_replied" => false,
      "root" => %{
        "from" => "Lin",
        "ts" => "1796025321.928149",
        "text" => "@claude-agent look at this"
      },
      "latest" => [
        %{
          "from" => "claude-agent",
          "ts" => "1796103755.497439",
          "text" => "PR #418 CI green. Merge now?"
        }
      ]
    }

    matter = %{
      "id" => "i-other-thread",
      "toolkit" => "slack",
      "url" => "https://acme.slack.com/archives/C1/p1796103755497439?thread_ts=1796025321.928149",
      "relationship" => "posted_where_your_work_is",
      "recipient" => "U01SELF001",
      "title" => "PR #418 CI green (head 0f14060). Merge now?",
      "excerpt" =>
        "PR #418 addressed all 5 review items and CI is green (head 0f14060). Customer is chasing this fix. Merge now?",
      "facts" => %{"channelName" => "acme-app"},
      "linked" => [thread_link]
    }

    %{"candidates" => [projected]} =
      ProactiveCheck.attention_input([matter], [], [], @now, [], nil, identity)

    assert projected["slackAudience"] == "other_thread"

    # Both portrait-linked and named-linked interrupt/ask answers are downgraded to briefing.
    for {decision, link} <- [
          {"interrupt", "portrait"},
          {"interrupt", "named"},
          {"ask", "portrait"}
        ] do
      answer = %{
        "id" => "i-other-thread",
        "decision" => decision,
        "role" => "act",
        "link" => link,
        "cost" => "Release waits on merge",
        "message" => "claude-agent 在 #acme-app 问你 PR #418 现在能不能合并。"
      }

      assert {:ok, {:settle, "briefing", settled}} =
               ProactiveCheck.decide(answer, matter, @now, [], member_identity: identity)

      assert settled["role"] == "reference"
      assert settled["link"] == "subscribed"
      assert settled["veto"] == "other_thread"
      assert settled["reason"] =~ "other participant"
    end

    # Signal decisions remain allowed.
    signal_answer = %{
      "id" => "i-other-thread",
      "decision" => "signal",
      "role" => "reference",
      "link" => "portrait",
      "cost" => "",
      "message" => "PR #418 is ready to merge in #acme-app."
    }

    assert {:ok, {:settle, "signal", _}} =
             ProactiveCheck.decide(signal_answer, matter, @now, [], member_identity: identity)

    # Home-tracked continuity (`continues` or `link: "conversation"`) still routes.
    home_matters = [
      %{
        "id" => "m1",
        "key" => "pr-418",
        "subject" => "PR #418 release",
        "urgency" => "high",
        "decision" => "notify",
        "reason" => "Tracking PR #418",
        "changedAt" => "2026-12-01T04:00:00Z"
      }
    ]

    continued_answer = %{
      "id" => "i-other-thread",
      "continues" => "m1",
      "decision" => "interrupt",
      "role" => "act",
      "link" => "portrait",
      "cost" => "Tracked PR is ready",
      "message" => "PR #418 is ready to merge."
    }

    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(continued_answer, matter, @now, home_matters,
               member_identity: identity
             )

    conv_answer = %{
      "id" => "i-other-thread",
      "decision" => "interrupt",
      "role" => "act",
      "link" => "conversation",
      "cost" => "Owner asked about PR #418 in Home",
      "message" => "PR #418 is ready to merge."
    }

    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(conv_answer, matter, @now, [], member_identity: identity)

    interrupt_answer = %{
      "id" => "i-other-thread",
      "decision" => "interrupt",
      "role" => "act",
      "link" => "portrait",
      "cost" => "Needs action now",
      "message" => "PR #418 needs attention."
    }

    # Unclaimed bot-only alert thread (`human_participants: []`) is not vetoed.
    bot_only = Map.put(matter, "linked", [Map.put(thread_link, "human_participants", [])])

    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(interrupt_answer, bot_only, @now, [],
               member_identity: identity
             )

    # Truncated thread (`owner_in_thread: nil`) fails open.
    truncated =
      Map.put(matter, "linked", [
        Map.merge(thread_link, %{"owner_in_thread" => nil, "truncated" => true})
      ])

    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(interrupt_answer, truncated, @now, [],
               member_identity: identity
             )

    # Thread where owner participated (`owner_in_thread: true`) routes normally.
    owner_in = Map.put(matter, "linked", [Map.put(thread_link, "owner_in_thread", true)])

    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(interrupt_answer, owner_in, @now, [],
               member_identity: identity
             )

    # Thread-wide broadcast preserves escalation.
    broadcast_in_thread =
      Map.put(matter, "linked", [Map.put(thread_link, "has_broadcast", true)])

    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(interrupt_answer, broadcast_in_thread, @now, [],
               member_identity: identity
             )

    broadcast_in_root_text =
      Map.put(matter, "linked", [
        put_in(thread_link, ["root", "text"], "<!channel> PR #418 needs review")
      ])

    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(interrupt_answer, broadcast_in_root_text, @now, [],
               member_identity: identity
             )

    # Missing member identity fails open.
    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(interrupt_answer, matter, @now, [], member_identity: nil)
  end

  test "other_thread allows portrait-term-grounded urgent or deadline handoffs and parses date-only due" do
    identity = %{
      "name" => "Lin Wei",
      "email" => "linwei@example.com",
      "accounts" => [%{"toolkit" => "slack", "userId" => "UOWNER", "name" => "linwei"}]
    }

    matter =
      %{
        "id" => "i-implicit-handoff",
        "toolkit" => "slack",
        "relationship" => "posted_where_your_work_is",
        "recipient" => "UOWNER",
        "title" => "Whoever owns the Windows shell needs to check before today's release cut",
        "excerpt" => "Whoever owns the Windows shell needs to check before today's release cut",
        "linked" => [
          %{
            "kind" => "slack_thread",
            "channel" => "#desktop-dev",
            "replies" => 2,
            "starter" => "Li Qiang",
            "human_participants" => ["Li Qiang", "Han Zhou"],
            "owner_in_thread" => false,
            "owner_replied" => false,
            "latest" => [
              %{
                "from" => "Han Zhou",
                "text" => "Only acme/desktop-shell Windows build crashes on wake"
              },
              %{
                "from" => "Li Qiang",
                "text" =>
                  "Whoever owns the Windows shell needs to check before today's release cut"
              }
            ]
          }
        ]
      }
      |> ProactiveCheck.attach_portrait_terms(["desktop-shell", "FluxNote"])

    assert matter["matchedPortraitTerms"] == ["desktop-shell"]

    deadline_handoff = %{
      "id" => "i-implicit-handoff",
      "decision" => "interrupt",
      "role" => "act",
      "link" => "portrait",
      "reversible" => true,
      "due" => "2026-12-02",
      "cost" => "Release cut today is blocked on desktop-shell owner",
      "message" => "Li Qiang 在 #desktop-dev 提到 desktop-shell 阻塞今天发版。"
    }

    assert {:ok, {:handoff, handoff_item, _msg}} =
             ProactiveCheck.decide(deadline_handoff, matter, @now, [], member_identity: identity)

    assert get_in(handoff_item, ["assessment", "due"]) == "2026-12-02T18:00:00Z"

    # Reversible undated portrait interrupt on an uninvolved thread stays vetoed.
    undated_reversible = Map.put(deadline_handoff, "due", nil)

    assert {:ok, {:settle, "briefing", vetoed}} =
             ProactiveCheck.decide(undated_reversible, matter, @now, [],
               member_identity: identity
             )

    assert vetoed["reason"] =~ "other participant"

    # Without matchedPortraitTerms, even a dated portrait interrupt stays vetoed.
    unmatched = Map.delete(matter, "matchedPortraitTerms")

    assert {:ok, {:settle, "briefing", unmatched_vetoed}} =
             ProactiveCheck.decide(deadline_handoff, unmatched, @now, [],
               member_identity: identity
             )

    assert unmatched_vetoed["reason"] =~ "other participant"
  end

  test "unaddressed watched-channel Slack messages project slackAudience=unaddressed_group, ignore slack_channel_after for portrait terms, and veto reversible undated chatter" do
    identity = %{
      "name" => "Alex Chen",
      "email" => "alex@example.com",
      "accounts" => [%{"toolkit" => "slack", "userId" => "UOWNER", "name" => "alex"}]
    }

    matter = %{
      "id" => "i-open-group",
      "toolkit" => "slack",
      "relationship" => "posted_where_your_work_is",
      "recipient" => "UOWNER",
      "title" => "Do you all need one of these? Costs a few hundred a year",
      "excerpt" => "Do you all need one of these? Costs a few hundred a year",
      "linked" => [
        %{
          "kind" => "slack_channel_after",
          "channel" => "#project-alpha",
          "messages" => 1,
          "owner_replied" => false,
          "first" => [%{"from" => "Sam", "text" => "Unrelated later update about Medalsmith"}]
        }
      ]
    }

    # Later unrelated messages in slack_channel_after must NOT confer matchedPortraitTerms.
    assert ProactiveCheck.matched_portrait_terms(matter, ["Medalsmith"]) == []

    earlier = [
      %{
        "id" => "m3",
        "key" => "slack:relay",
        "subject" => "Relay discussion",
        "urgency" => "high",
        "decision" => "notify",
        "reason" => "Earlier notification",
        "changedAt" => "2026-12-01T17:10:00Z"
      }
    ]

    assert %{"candidates" => [projected]} =
             ProactiveCheck.attention_input([matter], [], [], @now, earlier, nil, identity)

    assert projected["slackAudience"] == "unaddressed_group"

    # Reversible undated interrupt/ask settles as briefing even with stale `continues`.
    for decision <- ~w(interrupt ask) do
      answer = %{
        "id" => "i-open-group",
        "continues" => "m3",
        "decision" => decision,
        "role" => "act",
        "link" => "portrait",
        "reversible" => true,
        "due" => nil,
        "cost" => "Teammate waiting on input",
        "message" => "Teammate asked in #project-alpha whether you need this."
      }

      assert {:ok, {:settle, "briefing", vetoed}} =
               ProactiveCheck.decide(answer, matter, @now, earlier, member_identity: identity)

      assert vetoed["role"] == "reference"
      assert vetoed["link"] == "subscribed"
      assert vetoed["veto"] == "unaddressed_group"
      assert vetoed["reason"] =~ "does not address this member"
    end

    # Claiming `link: "named"` or `link: "assigned"` on an unaddressed group message is still vetoed,
    # even when `reversible: false` and `due` is populated.
    for false_link <- ~w(named assigned) do
      named_claim = %{
        "id" => "i-open-group",
        "decision" => "interrupt",
        "role" => "act",
        "link" => false_link,
        "reversible" => false,
        "due" => "2026-09-12T13:00:00Z",
        "cost" => "Directly asked you",
        "message" => "Someone asked you directly."
      }

      assert {:ok, {:settle, "briefing", vetoed_named}} =
               ProactiveCheck.decide(named_claim, matter, @now, [], member_identity: identity)

      assert vetoed_named["role"] == "reference"
      assert vetoed_named["link"] == "subscribed"
      assert vetoed_named["veto"] == "unaddressed_group"
    end

    # Irreversible live failure (e.g. outage) with portrait link still routes.
    outage_answer = %{
      "id" => "i-open-group",
      "decision" => "interrupt",
      "role" => "act",
      "link" => "portrait",
      "reversible" => false,
      "due" => nil,
      "cost" => "Production users are seeing 500 errors now",
      "message" => "Production login is returning 500s in #project-alpha."
    }

    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(outage_answer, matter, @now, [], member_identity: identity)

    # Explicit deadline with portrait link still routes.
    deadline_answer = %{
      "id" => "i-open-group",
      "decision" => "interrupt",
      "role" => "act",
      "link" => "portrait",
      "reversible" => true,
      "due" => "2026-09-12T15:00:00Z",
      "cost" => "Release cut closes in 3 hours",
      "message" => "Release cut closes at 15:00 UTC."
    }

    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(deadline_answer, matter, @now, [], member_identity: identity)

    # Direct continuation of the member's own Home conversation still routes.
    conv_answer = %{
      "id" => "i-open-group",
      "decision" => "interrupt",
      "role" => "act",
      "link" => "conversation",
      "reversible" => true,
      "due" => nil,
      "cost" => "Follow-up to what you asked Comma in Home",
      "message" => "Follow-up in #project-alpha on the item you asked about."
    }

    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(conv_answer, matter, @now, [], member_identity: identity)

    signal_answer = %{
      "id" => "i-open-group",
      "decision" => "signal",
      "role" => "reference",
      "link" => "portrait",
      "reversible" => true,
      "due" => nil,
      "cost" => "",
      "message" => "Notable update in #project-alpha."
    }

    assert {:ok, {:settle, "signal", _}} =
             ProactiveCheck.decide(signal_answer, matter, @now, [], member_identity: identity)

    reversible_portrait = %{
      "id" => "i-open-group",
      "decision" => "interrupt",
      "role" => "act",
      "link" => "portrait",
      "reversible" => true,
      "due" => nil,
      "cost" => "Needs your input",
      "message" => "Needs your input."
    }

    # Explicit mention, broadcast, bot-only alert thread, or truncated thread clears slackAudience.
    for variant <- [
          Map.put(matter, "title", "<@UOWNER> do you need this?"),
          Map.put(matter, "title", "<!channel> do you need this?"),
          Map.put(matter, "linked", [
            %{
              "kind" => "slack_thread",
              "replies" => 0,
              "owner_in_thread" => false,
              "human_participants" => []
            }
          ]),
          Map.put(matter, "linked", [
            %{
              "kind" => "slack_thread",
              "replies" => 2,
              "owner_in_thread" => nil,
              "truncated" => true,
              "human_participants" => ["USAM"]
            }
          ])
        ] do
      assert %{"candidates" => [v_proj]} =
               ProactiveCheck.attention_input([variant], [], [], @now, [], nil, identity)

      refute Map.has_key?(v_proj, "slackAudience")

      assert {:ok, {:handoff, _item, _msg}} =
               ProactiveCheck.decide(reversible_portrait, variant, @now, [],
                 member_identity: identity
               )
    end

    # Missing member identity fails safe.
    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(reversible_portrait, matter, @now, [], member_identity: nil)
  end

  test "slack_bystander_veto vetoes link=assigned across all bystander audiences and decisions while preserving addressed, non-Slack, and quiet portrait updates" do
    identity = %{
      "name" => "Alex Chen",
      "email" => "alex@example.com",
      "accounts" => [%{"toolkit" => "slack", "userId" => "UOWNER", "name" => "alex"}]
    }

    bystander_cases = [
      {"other_users",
       %{
         "id" => "i-assigned-other-users",
         "toolkit" => "slack",
         "relationship" => "posted_where_your_work_is",
         "recipient" => "UOWNER",
         "title" => "<@UOTHER> please review this",
         "excerpt" => "<@UOTHER> please review this",
         "facts" => %{"channelName" => "team-eng", "userNames" => %{"UOTHER" => "sam"}}
       }},
      {"other_thread",
       %{
         "id" => "i-assigned-other-thread",
         "toolkit" => "slack",
         "relationship" => "posted_where_your_work_is",
         "recipient" => "UOWNER",
         "title" => "Updated the PR, ready to merge?",
         "excerpt" => "Updated the PR, ready to merge?",
         "facts" => %{"channelName" => "team-eng"},
         "linked" => [
           %{
             "kind" => "slack_thread",
             "channel" => "#team-eng",
             "replies" => 4,
             "starter" => "Sam",
             "human_participants" => ["Sam"],
             "owner_in_thread" => false,
             "owner_replied" => false
           }
         ]
       }},
      {"unaddressed_group",
       %{
         "id" => "i-assigned-unaddressed",
         "toolkit" => "slack",
         "relationship" => "posted_where_your_work_is",
         "recipient" => "UOWNER",
         "title" => "General Zan update in the channel",
         "excerpt" => "General Zan update in the channel",
         "matchedPortraitTerms" => ["Zan"],
         "facts" => %{"channelName" => "team-eng"}
       }}
    ]

    home_matters = [
      %{
        "id" => "m-home-1",
        "key" => "pr-418",
        "subject" => "PR #418 release",
        "urgency" => "high",
        "decision" => "notify",
        "reason" => "Tracking PR #418",
        "changedAt" => "2026-12-01T04:00:00Z"
      }
    ]

    now_ms = DateTime.to_unix(@now, :millisecond)

    for {expected_veto, matter} <- bystander_cases,
        decision <- ~w(interrupt ask signal) do
      answer =
        %{
          "id" => matter["id"],
          "decision" => decision,
          "role" => if(decision == "signal", do: "reference", else: "act"),
          "link" => "assigned",
          "reversible" => false,
          "due" => "2026-11-11T10:00:00Z",
          "cost" => "Claimed assigned to member",
          "message" => "Needs your attention in #team-eng."
        }
        |> then(fn a ->
          if expected_veto == "other_thread" and decision in ~w(interrupt ask),
            do: Map.put(a, "continues", "m-home-1"),
            else: a
        end)

      matters_arg =
        if expected_veto == "other_thread" and decision in ~w(interrupt ask),
          do: home_matters,
          else: []

      assert {:ok, {:settle, "briefing", vetoed}} =
               ProactiveCheck.decide(answer, matter, @now, matters_arg, member_identity: identity)

      assert vetoed["role"] == "reference"
      assert vetoed["link"] == "subscribed"
      assert vetoed["veto"] == expected_veto
      assert vetoed["model_decision"] == decision
      refute Map.has_key?(vetoed, "due")
      assert ProactiveCheck.due_wake_for(matter, vetoed, now_ms) == nil
    end

    # Direct @-mention to this member (`mentioned_you` and watched-channel `:addressed`)
    # with link="assigned" still routes.
    for {id, relationship} <- [
          {"i-addressed-slack", "mentioned_you"},
          {"i-watched-addressed-slack", "posted_where_your_work_is"}
        ] do
      addressed_slack = %{
        "id" => id,
        "toolkit" => "slack",
        "relationship" => relationship,
        "recipient" => "UOWNER",
        "title" => "<@UOWNER> please sign off on this release",
        "excerpt" => "<@UOWNER> please sign off on this release",
        "facts" => %{"channelName" => "team-eng"}
      }

      if relationship == "posted_where_your_work_is" do
        assert CommaWeb.ProactiveAttentionSource.slack_audience(addressed_slack, identity) ==
                 :addressed
      end

      addressed_answer = %{
        "id" => id,
        "decision" => "interrupt",
        "role" => "act",
        "link" => "assigned",
        "cost" => "Release waits on your sign-off",
        "message" => "Release waits on your sign-off in #team-eng."
      }

      assert {:ok, {:handoff, _item, _msg}} =
               ProactiveCheck.decide(addressed_answer, addressed_slack, @now, [],
                 member_identity: identity
               )
    end

    # Non-Slack source (e.g. GitHub assigned issue) with link="assigned" still routes.
    github_assigned = %{
      "id" => "i-github-assigned",
      "toolkit" => "github",
      "relationship" => "assigned_to_you",
      "title" => "Fix flaky checkout test",
      "excerpt" => "Assigned to you on AFK-surf/Cue"
    }

    github_answer = %{
      "id" => "i-github-assigned",
      "decision" => "interrupt",
      "role" => "act",
      "link" => "assigned",
      "cost" => "Assigned GitHub issue blocks release",
      "message" => "GitHub issue assigned to you blocks release."
    }

    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(github_answer, github_assigned, @now, [],
               member_identity: identity
             )

    {_, unaddressed_matter} = List.last(bystander_cases)

    portrait_signal = %{
      "id" => unaddressed_matter["id"],
      "decision" => "signal",
      "role" => "reference",
      "link" => "portrait",
      "cost" => "",
      "message" => "Notable portrait-grounded update in #team-eng."
    }

    assert {:ok, {:settle, "signal", _}} =
             ProactiveCheck.decide(portrait_signal, unaddressed_matter, @now, [],
               member_identity: identity
             )
  end

  test "started confirmed calendar events never interrupt or spend reserve, and calendar-role pool events skip redundant start-time due wakes" do
    # Staging regression: a 16:00-16:30 CST (08:00-08:30Z) meeting screened at 16:19 CST (08:19Z).
    now_in_progress = ~U[2026-12-01 08:19:52Z]
    now_before_start = ~U[2026-12-01 06:34:17Z]

    gcal_event = %{
      "id" => "cal-vamo-1",
      "toolkit" => "googlecalendar",
      "app" => "Google Calendar",
      "relationship" => "your_upcoming_events",
      "title" => "VAMO 13 项反馈内部会",
      "url" => "https://calendar.google.com/event?eid=vamo1",
      "facts" => %{
        "start" => %{"dateTime" => "2026-12-01T16:00:00+08:00", "timeZone" => "Asia/Shanghai"},
        "end" => %{"dateTime" => "2026-12-01T16:30:00+08:00", "timeZone" => "Asia/Shanghai"},
        "attendeeCount" => 3
      }
    }

    outlook_event = %{
      "id" => "cal-outlook-1",
      "toolkit" => "outlook",
      "app" => "Outlook",
      "relationship" => "your_recent_inbox_and_upcoming_events",
      "title" => "Customer Escalation Sync",
      "url" => "https://outlook.office.com/calendar/e1",
      "facts" => %{
        "start" => %{"dateTime" => "2026-12-01T08:00:00.0000000", "timeZone" => "UTC"},
        "end" => %{"dateTime" => "2026-12-01T08:30:00.0000000", "timeZone" => "UTC"},
        "attendeeCount" => 2
      }
    }

    interrupt_answer = %{
      "id" => "cal-vamo-1",
      "role" => "act",
      "link" => "account",
      "cost" => "Meeting is already halfway through.",
      "due" => "2026-12-01T08:19:39Z",
      "reversible" => true,
      "decision" => "interrupt",
      "reason" => "Meeting already started 19 minutes ago.",
      "message" => "The VAMO meeting is already underway."
    }

    # Once start time has passed, primary screening settles as briefing (role: calendar) and reserve is denied.
    assert {:ok, {:settle, "briefing", settled}} =
             ProactiveCheck.decide(interrupt_answer, gcal_event, now_in_progress)

    assert settled["role"] == "calendar"
    assert settled["reason"] == "Calendar event has already started."

    assert {:ok, {:settle, "briefing", outlook_settled}} =
             ProactiveCheck.decide(
               Map.put(interrupt_answer, "id", "cal-outlook-1"),
               outlook_event,
               now_in_progress
             )

    assert outlook_settled["role"] == "calendar"

    started_item =
      gcal_event
      |> Map.put("role", "act")
      |> Map.put("assessment", %{
        "cost" => "Meeting underway",
        "due" => "2026-12-01T08:19:39Z",
        "reversible" => true
      })

    refute ProactiveCheck.reserve_eligible?(started_item, now_in_progress)

    # Confirmed calendar items settled as role=calendar do not schedule redundant due_at wakes
    # (ProactiveMeetingPrep owns the 5..35m pre-meeting window).
    cal_assessment = %{
      "role" => "calendar",
      "due" => "2026-12-01T08:00:00Z",
      "reversible" => true
    }

    assert is_nil(
             ProactiveCheck.due_wake_for(
               gcal_event,
               cal_assessment,
               DateTime.to_unix(now_before_start, :millisecond)
             )
           )

    # Non-calendar items (e.g. a Slack/mail invitation message) still preserve due_wake.
    slack_invite = %{
      "id" => "s1",
      "toolkit" => "slack",
      "relationship" => "direct_message_to_you"
    }

    assert is_integer(
             ProactiveCheck.due_wake_for(
               slack_invite,
               cal_assessment,
               DateTime.to_unix(now_before_start, :millisecond)
             )
           )
  end

  test "routine Google Calendar Notification reminder emails settle as calendar briefing while cancellations and human mail remain unrestricted" do
    now = ~U[2026-12-04 01:51:00Z]

    reminder_via_context = %{
      "id" => "gmail-cal-1",
      "toolkit" => "gmail",
      "app" => "Gmail",
      "relationship" => "awaiting_your_reply",
      "title" => "Notification: Morning tea Meeting @ Fri Dec 4, 2026 10:00 - 10:30 (GMT+8)",
      "url" => "https://mail.google.com/mail/#inbox/gmail-cal-1",
      "context" => %{
        "scope" => "record_excerpt",
        "text" =>
          "sender: Google Calendar <calendar-notification@google.com>\nmessageText: Join Zoom Meeting"
      }
    }

    reminder_via_facts = %{
      "id" => "gmail-cal-2",
      "toolkit" => "gmail",
      "app" => "Gmail",
      "relationship" => "awaiting_your_reply",
      "title" => "通知：早茶会 @ 2026年12月4日 10:00",
      "url" => "https://mail.google.com/mail/#inbox/gmail-cal-2",
      "facts" => %{"sender" => "calendar-notification@google.com"}
    }

    canceled_event = %{
      "id" => "gmail-cal-cancel",
      "toolkit" => "gmail",
      "app" => "Gmail",
      "relationship" => "awaiting_your_reply",
      "title" => "Canceled event: Customer Demo @ Fri Dec 4, 2026 10:00 - 10:30 (GMT+8)",
      "url" => "https://mail.google.com/mail/#inbox/gmail-cal-cancel",
      "context" => %{
        "scope" => "record_excerpt",
        "text" =>
          "sender: Google Calendar <calendar-notification@google.com>\nmessageText: This event has been canceled."
      }
    }

    human_notification = %{
      "id" => "gmail-human-notif",
      "toolkit" => "gmail",
      "app" => "Gmail",
      "relationship" => "awaiting_your_reply",
      "title" => "Notification: please approve today's release before 11:00",
      "url" => "https://mail.google.com/mail/#inbox/gmail-human-notif",
      "context" => %{
        "scope" => "record_excerpt",
        "text" => "sender: Alice <alice@example.com>\nmessageText: Waiting on your sign-off."
      }
    }

    interrupt_for = fn id ->
      %{
        "id" => id,
        "role" => "act",
        "link" => "account",
        "cost" => "Meeting starts in 9 minutes.",
        "due" => "2026-12-04T02:00:00Z",
        "reversible" => true,
        "decision" => "interrupt",
        "reason" => "Meeting starts soon.",
        "message" => "Your meeting starts in 9 minutes."
      }
    end

    assert {:ok, {:settle, "briefing", settled1}} =
             ProactiveCheck.decide(interrupt_for.("gmail-cal-1"), reminder_via_context, now)

    assert settled1["role"] == "calendar"
    assert settled1["veto"] == "routine_calendar_reminder_mail"

    assert {:ok, {:settle, "briefing", settled2}} =
             ProactiveCheck.decide(interrupt_for.("gmail-cal-2"), reminder_via_facts, now)

    assert settled2["role"] == "calendar"
    assert settled2["veto"] == "routine_calendar_reminder_mail"

    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(interrupt_for.("gmail-cal-cancel"), canceled_event, now)

    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(interrupt_for.("gmail-human-notif"), human_notification, now)
  end

  test "select_evidence_ids prioritizes human messages and PR reviews over CI failures and file edits" do
    now = ~U[2026-12-02 10:00:00Z]

    ci_items =
      for i <- 1..10 do
        %{
          "id" => "ci-#{i}",
          "relationship" => "failed_in_your_repo",
          "arrivedAt" => DateTime.add(now, i, :second)
        }
      end

    slack_dm = %{
      "id" => "slack-dm-1",
      "relationship" => "direct_message_to_you",
      "arrivedAt" => DateTime.add(now, -600, :second)
    }

    pr_review = %{
      "id" => "pr-rev-1",
      "relationship" => "review_requested_from_you",
      "arrivedAt" => DateTime.add(now, -500, :second)
    }

    selected = ProactiveCheck.select_evidence_ids(ci_items ++ [slack_dm, pr_review], 4)
    assert MapSet.size(selected) == 4
    assert MapSet.member?(selected, "slack-dm-1")
    assert MapSet.member?(selected, "pr-rev-1")
  end

  test "route_screened escalates all-permanent-provider-error multi-item batches to account-level snooze and backs off transient outages" do
    matter_a = %{"id" => "i1", "meeting_prep" => true}
    matter_b = %{"id" => "i2", "meeting_prep" => true}
    perm_err = {:error, {:model_error, "permanent_provider_error"}}

    assert {:error, {:provider_unavailable, "permanent_provider_error", nil}} =
             ProactiveCheck.route_screened(
               %{},
               %{},
               "home",
               %{id: "p1", user_id: "u1"},
               %{},
               [{matter_a, perm_err}, {matter_b, perm_err}],
               1_000_000
             )

    # Single-item permanent_provider_error still settles/isolates locally instead of snoozing the whole account.
    assert {:ok, :deferred} =
             ProactiveCheck.route_screened(
               %{},
               %{},
               "home",
               %{id: "p1", user_id: "u1"},
               %{},
               [{matter_a, perm_err}],
               1_000_000
             )

    # Progressive transient outage snooze: 15m -> 30m -> 60m -> 2h -> 4h -> 6h cap.
    assert ProactiveCheck.transient_outage_snooze_seconds(1) == 15 * 60
    assert ProactiveCheck.transient_outage_snooze_seconds(2) == 30 * 60
    assert ProactiveCheck.transient_outage_snooze_seconds(3) == 60 * 60
    assert ProactiveCheck.transient_outage_snooze_seconds(6) == 6 * 60 * 60
    assert ProactiveCheck.transient_outage_snooze_seconds(50) == 6 * 60 * 60
  end

  test "ProactiveEvidence preserves PR author and merge timestamps and Google/Outlook calendar ingestion strips legacy cue prep blocks" do
    raw_desc =
      "Human agenda: https://github.com/AFK-surf/Cue/pull/6114\n" <>
        "<!-- cue:meeting-preparation:begin --><h3>Meeting preparation</h3>" <>
        "<a href=\"https://github.com/AFK-surf/synchronicity/pull/156\">#156</a>" <>
        "<a href=\"https://github.com/AFK-surf/Cue/pull/1717\">#1717</a>" <>
        "<!-- cue:meeting-preparation:end -->\n" <>
        "<!-- comma:meeting-preparation:begin --><p>Fresh: https://github.com/AFK-surf/Cue/pull/6116</p><!-- comma:meeting-preparation:end -->"

    gcal_request = fn "GET", url, _opts ->
      cond do
        String.ends_with?(url, "/calendars/primary") ->
          {:ok, %{"id" => "member@example.com"}}

        String.contains?(url, "/calendars/primary/events") ->
          {:ok,
           %{
             "items" => [
               %{
                 "id" => "evt-standup",
                 "summary" => "Cue Team's Stand-up Meeting",
                 "htmlLink" => "https://www.google.com/calendar/event?eid=standup",
                 "status" => "confirmed",
                 "description" => raw_desc,
                 "start" => %{"dateTime" => "2026-12-03T06:00:00Z"},
                 "end" => %{"dateTime" => "2026-12-03T06:30:00Z"},
                 "attendees" => [
                   %{"email" => "member@example.com", "self" => true},
                   %{"email" => "peer@example.com"}
                 ]
               }
             ]
           }}
      end
    end

    assert {:ok, %{"items" => [gcal_item]}, _} =
             CommaWeb.RecommendationGoogleMemberSource.read("googlecalendar", gcal_request, @now)

    refute gcal_item["context"]["text"] =~ "cue:meeting-preparation"
    refute gcal_item["context"]["text"] =~ "#1717"
    assert gcal_item["context"]["text"] =~ "6114"
    assert gcal_item["context"]["text"] =~ "6116"

    matter = %{
      "url" => gcal_item["htmlLink"],
      "excerpt" => gcal_item["context"]["text"],
      "members" => []
    }

    matter = Map.put(matter, "members", [matter])
    targets = CommaWeb.ProactiveEvidence.targets(matter)
    urls = Enum.map(targets, &elem(&1, 1))

    assert "https://api.github.com/repos/AFK-surf/Cue/pulls/6114" in urls
    assert "https://api.github.com/repos/AFK-surf/Cue/pulls/6116" in urls
    refute Enum.any?(urls, &String.contains?(&1, "synchronicity/pulls/156"))
    refute Enum.any?(urls, &String.contains?(&1, "Cue/pulls/1717"))

    read =
      CommaWeb.ProactiveEvidence.read(
        [{:github, "https://api.github.com/repos/AFK-surf/Cue/pulls/1717", :issue}],
        fn :github, _url ->
          {:ok,
           %{
             "html_url" => "https://github.com/AFK-surf/Cue/pull/1717",
             "title" => "fix(drive): make local sync controls pause automatic transfers",
             "state" => "closed",
             "merged" => true,
             "draft" => false,
             "user" => %{"login" => "akinazuki"},
             "head" => %{"sha" => "c29622cc41977f65d4ce51523368984e486f0c1f"},
             "comments" => 0,
             "review_comments" => 2,
             "changed_files" => 5,
             "merged_at" => "2026-09-14T01:34:16Z",
             "closed_at" => "2026-09-14T01:34:16Z",
             "updated_at" => "2026-09-14T01:34:16Z"
           }}
        end
      )

    assert [
             %{
               "kind" => "github_pull_request",
               "state" => "closed",
               "merged" => true,
               "draft" => false,
               "author" => "akinazuki",
               "head_sha" => "c29622cc41977f65d4ce51523368984e486f0c1f",
               "comments" => 0,
               "review_comments" => 2,
               "changed_files" => 5,
               "merged_at" => "2026-09-14T01:34:16Z",
               "closed_at" => "2026-09-14T01:34:16Z",
               "updated_at" => "2026-09-14T01:34:16Z"
             }
           ] = read
  end

  test "ProactiveCheck.reconcile_fresh_and_prep yields confirmed calendar items to prep while keeping invites in fresh" do
    confirmed_record = %MemberSourceItem{
      id: "cal-1",
      toolkit: "googlecalendar",
      title: "Cue Team's Stand-up Meeting",
      relationship: "your_upcoming_events",
      facts: %{},
      provider_ids: %{},
      first_seen_at: @now
    }

    invite_record = %MemberSourceItem{
      id: "cal-2",
      toolkit: "googlecalendar",
      title: "New Design Review",
      relationship: "invited_you",
      facts: %{},
      provider_ids: %{},
      first_seen_at: @now
    }

    confirmed_view = ProactiveCheck.view(confirmed_record)
    invite_view = ProactiveCheck.view(invite_record)
    prep_confirmed = %{"id" => "mp:cal-1:1", "meeting_prep" => true, "record" => confirmed_record}
    prep_invite = %{"id" => "mp:cal-2:1", "meeting_prep" => true, "record" => invite_record}

    assert {[kept_fresh], [kept_prep], [covered]} =
             ProactiveCheck.reconcile_fresh_and_prep(
               [confirmed_view, invite_view],
               [prep_confirmed, prep_invite]
             )

    assert kept_fresh["id"] == "ical-2"
    assert kept_prep["id"] == "mp:cal-1:1"
    assert covered["id"] == "ical-1"
  end

  test "decide/5 accepts optional quietReason for owned act briefings and preserves audit fields on server vetoes" do
    schema_enum =
      get_in(CommaWeb.RecommendationRenderer.attention_schema(), [
        "properties",
        "quietReason",
        "enum"
      ])

    assert Enum.sort(Enum.reject(schema_enum, &is_nil/1)) ==
             Enum.sort(~w(portrait_muted ordinary_ci repeat tracked_future_due))

    matter = %{
      "id" => "i-act-gate",
      "toolkit" => "gmail",
      "relationship" => "awaiting_your_reply",
      "title" => "Action required: upload invoice for certificate order"
    }

    base_briefing = %{
      "id" => "i-act-gate",
      "decision" => "briefing",
      "role" => "act",
      "link" => "account",
      "repeats" => false,
      "code" => false,
      "cost" => "Certificate issuance stays blocked",
      "due" => nil,
      "reversible" => true,
      "reason" => "No explicit deadline stated",
      "message" => ""
    }

    assert {:ok, {:settle, "briefing", %{"role" => "act"}}} =
             ProactiveCheck.decide(Map.put(base_briefing, "quietReason", nil), matter, @now)

    # tracked_future_due WITH a real future due timestamp settles cleanly.
    assert {:ok, {:settle, "briefing", tracked}} =
             ProactiveCheck.decide(
               Map.merge(base_briefing, %{
                 "quietReason" => "tracked_future_due",
                 "due" => "2026-09-20T18:00:00Z"
               }),
               matter,
               @now
             )

    assert tracked["quiet_reason"] == "tracked_future_due"
    assert tracked["due"] == "2026-09-20T18:00:00Z"

    # Valid closed quiet reasons settle cleanly even without a due date.
    for reason <- ~w(portrait_muted ordinary_ci repeat) do
      assert {:ok, {:settle, "briefing", settled}} =
               ProactiveCheck.decide(Map.put(base_briefing, "quietReason", reason), matter, @now)

      assert settled["quiet_reason"] == reason
    end

    # Non-owned links and non-act roles may stay quiet with quietReason: nil.
    assert {:ok, {:settle, "briefing", _}} =
             ProactiveCheck.decide(
               Map.merge(base_briefing, %{"role" => "reference", "quietReason" => nil}),
               matter,
               @now
             )

    assert {:ok, {:settle, "briefing", _}} =
             ProactiveCheck.decide(
               Map.merge(base_briefing, %{"link" => "subscribed", "quietReason" => nil}),
               matter,
               @now
             )

    # Server vetoes preserve model_decision and veto reason in assessment.
    promo_matter = %{
      "id" => "i-promo",
      "toolkit" => "gmail",
      "relationship" => "mentions_your_work",
      "title" => "Release notes"
    }

    assert {:ok, {:settle, "briefing", promo_veto}} =
             ProactiveCheck.decide(
               %{
                 "id" => "i-promo",
                 "decision" => "interrupt",
                 "role" => "act",
                 "link" => "portrait",
                 "message" => "Check this out"
               },
               promo_matter,
               @now
             )

    assert promo_veto["model_decision"] == "interrupt"
    assert promo_veto["veto"] == "signal_only"

    assert {:ok, {:settle, "briefing", unroutable_veto}} =
             ProactiveCheck.decide(
               %{
                 "id" => "i-act-gate",
                 "decision" => "interrupt",
                 "role" => "act",
                 "link" => "subscribed",
                 "message" => "FYI"
               },
               matter,
               @now
             )

    assert unroutable_veto["model_decision"] == "interrupt"
    assert unroutable_veto["veto"] == "unroutable"
  end

  test "decide/5 bounds handoff message by 900 Unicode characters rather than UTF-8 bytes" do
    matter = %{
      "id" => "i-cjk",
      "toolkit" => "gmail",
      "relationship" => "awaiting_your_reply",
      "title" => "审批请求"
    }

    zh_850 = String.duplicate("请", 850)
    assert byte_size(zh_850) == 2_550

    answer = %{
      "id" => "i-cjk",
      "decision" => "interrupt",
      "role" => "act",
      "link" => "named",
      "message" => zh_850
    }

    assert {:ok, {:handoff, _item, ^zh_850}} = ProactiveCheck.decide(answer, matter, @now)

    too_long = Map.put(answer, "message", String.duplicate("请", 901))
    assert {:error, :invalid_attention_decision} = ProactiveCheck.decide(too_long, matter, @now)
  end

  test "unaddressed_group allows grounded 14th work term matchedPortraitTerms duty while vetoing link=named and ungrounded chatter" do
    identity = %{
      "name" => "Alex Chen",
      "email" => "alex@example.com",
      "accounts" => [%{"toolkit" => "slack", "userId" => "UOWNER", "name" => "alex"}]
    }

    work_watch = Enum.map_join(1..14, ", ", &"term:WorkTerm#{&1}")

    targets =
      CommaWeb.MemberPortrait.targets([
        %{"text" => "About you · duty: owns services · 2026-12-01 · watch: #{work_watch}"},
        %{"text" => "About you · interest: keyboards · 2026-12-01 · watch: term:Keycaps"}
      ])

    grounded_matter =
      %{
        "id" => "i-grounded-group",
        "toolkit" => "slack",
        "relationship" => "posted_where_your_work_is",
        "recipient" => "UOWNER",
        "title" => "Anyone seeing WorkTerm14 export crash on Windows?",
        "excerpt" => "Anyone seeing WorkTerm14 export crash on Windows?"
      }
      |> ProactiveCheck.attach_portrait_terms(targets["terms"])

    assert grounded_matter["matchedPortraitTerms"] == ["WorkTerm14"]

    grounded_answer = %{
      "id" => "i-grounded-group",
      "decision" => "interrupt",
      "role" => "act",
      "link" => "portrait",
      "reversible" => true,
      "due" => nil,
      "cost" => "Teammate blocked on WorkTerm14 bug",
      "message" => "Someone reported a WorkTerm14 export crash in the channel."
    }

    assert {:ok, {:handoff, _item, _msg}} =
             ProactiveCheck.decide(grounded_answer, grounded_matter, @now, [],
               member_identity: identity
             )

    # Ungrounded chatter (no matched portrait terms, reversible, no due) is still vetoed.
    ungrounded_matter =
      %{
        "id" => "i-ungrounded-group",
        "toolkit" => "slack",
        "relationship" => "posted_where_your_work_is",
        "recipient" => "UOWNER",
        "title" => "Anyone want coffee after lunch?",
        "excerpt" => "Anyone want coffee after lunch?"
      }
      |> ProactiveCheck.attach_portrait_terms(targets["terms"])

    refute Map.has_key?(ungrounded_matter, "matchedPortraitTerms")

    assert {:ok, {:settle, "briefing", ungrounded_vetoed}} =
             ProactiveCheck.decide(
               Map.put(grounded_answer, "id", "i-ungrounded-group"),
               ungrounded_matter,
               @now,
               [],
               member_identity: identity
             )

    assert ungrounded_vetoed["veto"] == "unaddressed_group"
    assert ungrounded_vetoed["model_decision"] == "interrupt"

    # Claiming link="named" is still vetoed even when matchedPortraitTerms is populated.
    assert {:ok, {:settle, "briefing", vetoed}} =
             ProactiveCheck.decide(
               Map.put(grounded_answer, "link", "named"),
               grounded_matter,
               @now,
               [],
               member_identity: identity
             )

    assert vetoed["veto"] == "unaddressed_group"
    assert vetoed["model_decision"] == "interrupt"
  end

  test "notebook_for_items strips Latest briefing and pregate_notebook samples across active sections" do
    notebook = """
    # Comma notebook

    ## Needs you
    - Needs 1
    - Needs 2
    - Needs 3
    - Needs 4
    - Needs 5
    - Needs 6
    - Needs 7
    - Needs 8

    ## Latest briefing (12-11 08:00)
    - Unpushed routine snapshot item

    ## Coming up
    - Vanta compliance due 12-23
    - Certum order upload

    ## What you may have left open (your open obligations and threads)
    - Promised to send API docs

    ## Did not interrupt you
    - Quiet spam item
    """

    stripped = ProactiveCheck.notebook_for_items(notebook, [%{"id" => "i1"}])
    refute stripped =~ "Latest briefing"
    refute stripped =~ "Unpushed routine snapshot item"
    assert stripped =~ "Vanta compliance due 12-23"

    req = ProactiveCheck.pregate_request(%{"title" => "Check"}, [], notebook)
    lines = req["state"]["notebook"]

    refute Enum.any?(lines, &(&1 =~ "Unpushed routine snapshot item"))
    refute Enum.any?(lines, &(&1 =~ "Quiet spam item"))
    assert Enum.any?(lines, &(&1 =~ "Needs 1"))
    assert Enum.any?(lines, &(&1 =~ "Vanta compliance due 12-23"))
    assert Enum.any?(lines, &(&1 =~ "Promised to send API docs"))
  end

  test "signal decisions cannot bypass started-calendar, routine-calendar-reminder, or named Slack bystander vetoes" do
    now_in_progress = ~U[2026-12-01 08:19:52Z]

    started_event = %{
      "id" => "cal-started-sig",
      "toolkit" => "googlecalendar",
      "relationship" => "your_upcoming_events",
      "title" => "Standup",
      "facts" => %{
        "start" => %{"dateTime" => "2026-12-01T08:00:00Z"},
        "end" => %{"dateTime" => "2026-12-01T08:30:00Z"}
      }
    }

    signal_answer = fn id, link ->
      %{
        "id" => id,
        "decision" => "signal",
        "role" => "reference",
        "link" => link,
        "cost" => "",
        "reversible" => true,
        "message" => "FYI update."
      }
    end

    assert {:ok, {:settle, "briefing", settled_cal}} =
             ProactiveCheck.decide(
               signal_answer.("cal-started-sig", "account"),
               started_event,
               now_in_progress
             )

    assert settled_cal["veto"] == "started_calendar"

    reminder_mail = %{
      "id" => "gmail-cal-sig",
      "toolkit" => "gmail",
      "relationship" => "awaiting_your_reply",
      "title" => "Notification: Morning sync @ Tue Dec 1, 2026 08:30",
      "facts" => %{"sender" => "calendar-notification@google.com"}
    }

    assert {:ok, {:settle, "briefing", settled_mail}} =
             ProactiveCheck.decide(
               signal_answer.("gmail-cal-sig", "account"),
               reminder_mail,
               now_in_progress
             )

    assert settled_mail["veto"] == "routine_calendar_reminder_mail"

    identity = %{
      "name" => "Alex Chen",
      "email" => "alex@example.com",
      "accounts" => [%{"toolkit" => "slack", "userId" => "UOWNER", "name" => "alex"}]
    }

    other_user_slack = %{
      "id" => "slack-bystander-sig",
      "toolkit" => "slack",
      "relationship" => "posted_where_your_work_is",
      "recipient" => "UOWNER",
      "title" => "Hey <@UOTHER> please review this",
      "excerpt" => "Hey <@UOTHER> please review this",
      "facts" => %{"channelName" => "eng"}
    }

    # Claiming link="named" on a bystander Slack message is vetoed even for signal.
    assert {:ok, {:settle, "briefing", settled_slack}} =
             ProactiveCheck.decide(
               signal_answer.("slack-bystander-sig", "named"),
               other_user_slack,
               now_in_progress,
               [],
               member_identity: identity
             )

    assert settled_slack["veto"] == "other_users"

    # Portrait-grounded signal remains allowed on watched-channel bystander posts.
    assert {:ok, {:settle, "signal", _}} =
             ProactiveCheck.decide(
               signal_answer.("slack-bystander-sig", "portrait"),
               other_user_slack,
               now_in_progress,
               [],
               member_identity: identity
             )
  end

  test "a deferral that wakes before its due time is a recheck, and a due wakeup once that time comes" do
    held_until = DateTime.to_unix(~U[2026-12-22 09:00:00Z], :millisecond)
    due_at = DateTime.to_unix(~U[2026-12-22 14:00:00Z], :millisecond)

    record = %MemberSourceItem{
      id: "held-overnight",
      facts: %{},
      provider_ids: %{},
      attention: %{"outcome" => "deferred", "next_at" => held_until, "due_at" => due_at}
    }

    wake_reason = &ProactiveCheck.view(record, &1)["priorAttention"]["wakeReason"]

    assert wake_reason.(held_until) == "budget_recheck"
    assert wake_reason.(due_at - 1) == "budget_recheck"
    assert wake_reason.(due_at) == "due_wakeup"
  end

  test "a quiet-hours hold that ends early for a near deadline is a due wakeup, a plain morning end is not" do
    ms = &DateTime.to_unix(&1, :millisecond)

    wake_reason = fn due, next_at, due_at ->
      record = %MemberSourceItem{
        id: "held-overnight",
        facts: %{},
        provider_ids: %{},
        attention: %{
          "outcome" => "deferred",
          "reason" => "quiet_hours",
          "next_at" => ms.(next_at),
          "due_at" => ms.(due_at),
          "assessment" => %{"role" => "act", "due" => DateTime.to_iso8601(due)}
        }
      }

      ProactiveCheck.view(record, ms.(next_at))["priorAttention"]["wakeReason"]
    end

    # Arrived at 02:00, due at 07:00: woken at 05:00, two hours ahead.
    due = ~U[2026-12-22 07:00:00Z]
    assert wake_reason.(due, ~U[2026-12-22 05:00:00Z], due) == "due_wakeup"

    # Arrived at 23:00, due at 16:00: 09:00 only ends the hold, the reminder is at 10:00.
    assert wake_reason.(
             ~U[2026-12-22 16:00:00Z],
             ~U[2026-12-22 09:00:00Z],
             ~U[2026-12-22 10:00:00Z]
           ) == "budget_recheck"
  end

  test "retry and failure attention transitions preserve failure backoff and isolation" do
    after_defer = %{"outcome" => "deferred", "rechecks" => 4, "next_at" => 10_000, "at" => 1_000}

    # A timeout/failure counts failures without carrying legacy rechecks counters.
    after_fail = ProactiveCheck.next_failure_attention(after_defer, :model_timed_out, true, 2_000)
    assert after_fail["failures"] == 1
    refute Map.has_key?(after_fail, "rechecks")

    # A second failure marks isolated.
    after_fail2 =
      ProactiveCheck.next_failure_attention(after_fail, :model_timed_out, true, 3_000)

    assert after_fail2["failures"] == 2
    assert after_fail2["isolated"] == true

    # An :unclear / invalid-decision retry MUST NOT wipe failures or isolated.
    after_retry = ProactiveCheck.next_retry_attention(after_fail2, 4_000)
    assert after_retry["outcome"] == "retry"
    assert after_retry["attempts"] == 1
    assert after_retry["failures"] == 2
    assert after_retry["isolated"] == true
  end

  test "batch never starves fresh arrivals when an overdue retry is ready" do
    now = 10_000_000_000
    two_hours_ago = now - 2 * 60 * 60 * 1000

    make_view = fn id, attention ->
      %{
        "id" => id,
        "record" => %MemberSourceItem{id: id, attention: attention}
      }
    end

    fresh = for i <- 1..4, do: make_view.("fresh-#{i}", nil)

    overdue_retry =
      make_view.("retry-overdue", %{
        "outcome" => "retry",
        "failures" => 1,
        "at" => two_hours_ago
      })

    selected = ProactiveCheck.batch(fresh ++ [overdue_retry], now)
    selected_ids = Enum.map(selected, & &1["id"])

    # Every fresh urgent arrival is included AND the overdue retry makes bounded progress.
    for i <- 1..4, do: assert("fresh-#{i}" in selected_ids)
    assert "retry-overdue" in selected_ids

    # Under a flood of 24 fresh items, overdue retries still reserve bounded progress while fresh head items stay first.
    flood = for i <- 1..24, do: make_view.("flood-#{i}", nil)
    flood_batch = ProactiveCheck.batch(flood ++ [overdue_retry], now)
    assert length(flood_batch) == 24
    assert hd(flood_batch)["id"] == "flood-1"
    assert Enum.any?(flood_batch, &(&1["id"] == "retry-overdue"))
  end

  test "decide strips model-echoed current or arrival timestamps from due so reversible items cannot smuggle into reserve" do
    now = ~U[2026-12-05 06:54:44.326941Z]
    arrived = ~U[2026-12-05 06:53:44Z]

    matter = %{
      "id" => "login-alert-1",
      "toolkit" => "gmail",
      "relationship" => "awaiting_your_reply",
      "url" => "https://mail.google.com/mail/u/0/#inbox/login-alert-1",
      "arrivedAt" => DateTime.to_iso8601(arrived),
      "facts" => %{"messageTimestamp" => "2026-12-05T06:53:44Z"}
    }

    base_answer = %{
      "id" => "login-alert-1",
      "repeats" => false,
      "code" => false,
      "role" => "act",
      "link" => "account",
      "cost" => "Review new sign-in alert on your account.",
      "reversible" => true,
      "decision" => "interrupt",
      "reason" => "Account alert.",
      "message" => "New sign-in alert arrived — was this you?"
    }

    for echoed_due <- [
          DateTime.to_iso8601(now),
          "2026-12-05T06:54:44Z",
          "2026-12-05T06:53:44Z"
        ] do
      assert {:ok, {:handoff, item, _}} =
               ProactiveCheck.decide(Map.put(base_answer, "due", echoed_due), matter, now, [])

      assert is_nil(get_in(item, ["assessment", "due"]))
      refute ProactiveCheck.reserve_eligible?(item, now)
    end

    # Genuine future deadline on a reversible item is preserved and stays reserve-eligible within 6h.
    real_due = "2026-12-05T09:00:00Z"

    assert {:ok, {:handoff, deadline_item, _}} =
             ProactiveCheck.decide(Map.put(base_answer, "due", real_due), matter, now, [])

    assert get_in(deadline_item, ["assessment", "due"]) == real_due
    assert ProactiveCheck.reserve_eligible?(deadline_item, now)

    # Irreversible ongoing harm still qualifies for reserve even after synthetic now is stripped.
    assert {:ok, {:handoff, irrev_item, _}} =
             ProactiveCheck.decide(
               base_answer
               |> Map.put("reversible", false)
               |> Map.put("due", DateTime.to_iso8601(now)),
               matter,
               now,
               []
             )

    assert is_nil(get_in(irrev_item, ["assessment", "due"]))
    assert ProactiveCheck.reserve_eligible?(irrev_item, now)

    # Verification codes keep their parsed expiry untouched.
    assert {:ok, {:handoff, code_item, _}} =
             ProactiveCheck.decide(
               base_answer |> Map.put("code", true) |> Map.put("due", "2026-12-05T06:54:44Z"),
               matter,
               now,
               []
             )

    assert get_in(code_item, ["assessment", "due"]) == "2026-12-05T06:54:44Z"
  end

  test "attention_input preserves open_threads for meeting_prep, filters stale Home history with stable sentAt timestamps, and blocks Comma self-echoes" do
    now = ~U[2026-12-07 02:38:00Z]
    now_ms = DateTime.to_unix(now, :millisecond)

    notebook = """
    # Comma 记事本

    ## 你可能还没结的事（从你在 Slack 的发言里找的；已经结了或不归你，告诉我一声）

    - [把 Chromium base 传 R2](https://team.slack.com/archives/C0BEVT4QPC7/p1796548000000000) — 你答应的；记录于 12-06

    ## 我对你的了解（存在精简工作区里，说错了请告诉我）

    - 关于你 · 职责: 负责浏览器底层 · 2026-12-06
    """

    home_messages = [
      %{
        "kind" => "message",
        "actor_type" => "agent",
        "created_at" => now_ms - 15 * 60 * 60 * 1000,
        "content" => [%{"type" => "text", "text" => "15 hours ago stale reminder"}]
      },
      %{
        "kind" => "message",
        "actor_type" => "agent",
        "created_at" => now_ms - 30 * 60 * 1000,
        "content" => [%{"type" => "text", "text" => "30 min ago comma message"}]
      },
      %{
        "kind" => "message",
        "actor_type" => "user",
        "created_at" => now_ms - 15 * 60 * 1000,
        "content" => [%{"type" => "text", "text" => "15 min ago member note"}]
      }
    ]

    meeting = %{
      "id" => "mp:cal-1:1",
      "meeting_prep" => true,
      "app" => "Google Calendar",
      "title" => "Cue Team's Stand-up Meeting",
      "url" => "https://calendar.google.com/event?eid=standup"
    }

    prep_input = ProactiveCheck.attention_input([meeting], home_messages, [], now, [], notebook)
    assert prep_input["notebook"] =~ "把 Chromium base 传 R2"
    assert prep_input["notebook"] =~ "负责浏览器底层"

    assert prep_input["conversation"] == [
             %{
               "from" => "member",
               "text" => "15 min ago member note",
               "sentAt" => "2026-12-07T02:23:00Z"
             }
           ]

    # Preserved open-thread URLs remain verified on meeting_prep as well.
    sanitized =
      ProactiveCheck.sanitize_message_links(
        "你还欠 [R2 上传](https://team.slack.com/archives/C0BEVT4QPC7/p1796548000000000)",
        meeting,
        [],
        notebook: notebook
      )

    assert sanitized =~ "https://team.slack.com/archives/C0BEVT4QPC7/p1796548000000000"
    assert sanitized =~ "R2 上传"

    # Regular items keep fresh open_threads and both member + comma messages within 6h.
    slack_item = %{
      "id" => "i1",
      "app" => "Slack",
      "title" => "New Slack mention",
      "url" => "https://team.slack.com/archives/C1/p2"
    }

    normal_input =
      ProactiveCheck.attention_input([slack_item], home_messages, [], now, [], notebook)

    assert normal_input["notebook"] =~ "把 Chromium base 传 R2"

    assert normal_input["conversation"] == [
             %{
               "from" => "comma",
               "text" => "30 min ago comma message",
               "sentAt" => "2026-12-07T02:08:00Z"
             },
             %{
               "from" => "member",
               "text" => "15 min ago member note",
               "sentAt" => "2026-12-07T02:23:00Z"
             }
           ]
  end

  test "a quiet action is checked again two hours before a same-day deadline" do
    ten = DateTime.to_unix(~U[2026-12-24 10:00:00Z], :millisecond)
    hour = 3_600_000

    wake = fn due, at ->
      assessment = %{"role" => "act", "due" => "2026-12-24T#{due}:00:00Z", "reversible" => true}
      ProactiveCheck.due_wake_for(%{}, assessment, ten + at * hour)
    end

    assert wake.(15, 0) == ten + 3 * hour
    assert wake.(20, 0) == ten + 4 * hour
    assert wake.(20, 4) == ten + 8 * hour
    assert wake.(20, 8) == ten + 10 * hour
  end

  test "parse_due respects member timezone, due_wake stages multi-day wakeups, and Jev pregate bypasses wakeups and portrait-matched junk" do
    # Date-only deadlines map to 18:00 local workday end in the member's timezone.
    assert ProactiveCheck.parse_due("2026-12-24", "Asia/Shanghai") == "2026-12-24T10:00:00Z"
    assert ProactiveCheck.parse_due("2026-12-24", "America/Los_Angeles") == "2026-12-25T02:00:00Z"
    assert ProactiveCheck.parse_due("2026-12-24", "Etc/UTC") == "2026-12-24T18:00:00Z"

    # 14-day reversible obligation wakes at T-3d -> T-24h -> T-6h -> T-2h -> T-0.
    due_iso = "2026-12-24T10:00:00Z"
    due_ms = DateTime.to_unix(~U[2026-12-24 10:00:00Z], :millisecond)
    matter = %{"id" => "vanta", "toolkit" => "gmail", "relationship" => "awaiting_your_reply"}
    assessment = %{"role" => "act", "due" => due_iso, "reversible" => true}

    day0_ms = DateTime.to_unix(~U[2026-12-10 10:00:00Z], :millisecond)
    assert ProactiveCheck.due_wake_for(matter, assessment, day0_ms) == due_ms - 3 * 86_400_000

    day11_ms = due_ms - 3 * 86_400_000
    assert ProactiveCheck.due_wake_for(matter, assessment, day11_ms) == due_ms - 86_400_000

    day13_ms = due_ms - 86_400_000
    assert ProactiveCheck.due_wake_for(matter, assessment, day13_ms) == due_ms - 6 * 3_600_000

    day14_noon_ms = due_ms - 6 * 3_600_000

    assert ProactiveCheck.due_wake_for(matter, assessment, day14_noon_ms) ==
             due_ms - 2 * 3_600_000

    # Woken item exposes priorAttention in view/model_view and bypasses Jev pregate.
    woken_record = %MemberSourceItem{
      id: "vanta-row",
      source_id: "src-gmail",
      toolkit: "gmail",
      app: "Gmail",
      title: "Vanta SOC 2 tasks due Dec 24",
      url: "https://mail.google.com/mail/u/0/#inbox/vanta",
      excerpt: "Complete compliance tasks before Dec 24",
      relationship: "awaiting_your_reply",
      facts: %{},
      provider_ids: %{},
      first_seen_at: ~U[2026-12-10 10:00:00Z],
      attention: %{
        "outcome" => "quiet",
        "due_at" => day11_ms,
        "reason" => "Multi-day compliance deadline",
        "assessment" => %{"due" => due_iso}
      }
    }

    view = ProactiveCheck.view(woken_record, day11_ms)
    assert view["priorAttention"]["wakeReason"] == "due_wakeup"
    assert view["priorAttention"]["due"] == due_iso
    assert ProactiveCheck.bypass_jev_pregate?(view)

    %{"candidates" => [cand]} =
      ProactiveCheck.attention_input([view], [], [], ~U[2026-12-21 10:00:00Z])

    assert cand["priorAttention"]["wakeReason"] == "due_wakeup"

    # Portrait-matched junk bypasses Jev pregate; generic unmatched junk does not.
    matched_junk = %{
      "relationship" => "in_your_junk_folder",
      "title" => "Tripo Live2D collab",
      "matchedPortraitTerms" => ["Live2D"]
    }

    plain_junk = %{
      "relationship" => "in_your_junk_folder",
      "title" => "Generic discount newsletter"
    }

    assert ProactiveCheck.bypass_jev_pregate?(matched_junk)
    refute ProactiveCheck.bypass_jev_pregate?(plain_junk)
  end

  test "quiet_hours_until_ms defers non-urgent overnight items to 09:00 local time and allows urgent pierces" do
    # 2026-12-11 00:00:00 Asia/Singapore == 2026-12-10T16:00:00Z
    midnight_sgt_ms = DateTime.to_unix(~U[2026-12-10 16:00:00Z], :millisecond)
    morning_sgt_ms = DateTime.to_unix(~U[2026-12-11 01:00:00Z], :millisecond)
    late_evening_sgt_ms = DateTime.to_unix(~U[2026-12-10 14:30:00Z], :millisecond)
    daytime_sgt_ms = DateTime.to_unix(~U[2026-12-11 01:00:00Z], :millisecond)
    before_quiet_sgt_ms = DateTime.to_unix(~U[2026-12-10 13:59:00Z], :millisecond)

    next_day_due_item = %{
      "assessment" => %{"due" => "2026-12-11T10:00:00Z", "reversible" => true}
    }

    # Midnight & late evening (22:30) defer ordinary and signal to 09:00 SGT.
    assert ProactiveCheck.quiet_hours_until_ms(
             "Asia/Singapore",
             next_day_due_item,
             "ordinary",
             midnight_sgt_ms
           ) == morning_sgt_ms

    assert ProactiveCheck.quiet_hours_until_ms(
             "Asia/Singapore",
             next_day_due_item,
             "signal",
             late_evening_sgt_ms
           ) == morning_sgt_ms

    # Daytime hours (09:00..21:59 local) and unset/UTC timezones do not defer.
    assert ProactiveCheck.quiet_hours_until_ms(
             "Asia/Singapore",
             next_day_due_item,
             "ordinary",
             daytime_sgt_ms
           ) == nil

    assert ProactiveCheck.quiet_hours_until_ms(
             "Asia/Singapore",
             next_day_due_item,
             "ordinary",
             before_quiet_sgt_ms
           ) == nil

    assert ProactiveCheck.quiet_hours_until_ms(
             "Etc/UTC",
             next_day_due_item,
             "ordinary",
             midnight_sgt_ms
           ) == nil

    assert ProactiveCheck.quiet_hours_until_ms(
             nil,
             next_day_due_item,
             "ordinary",
             midnight_sgt_ms
           ) == nil

    # Urgent exceptions to both windows: fresh non-junk OTP codes, non-junk/non-signal due <= 2h,
    # and non-junk irreversible reserve emergencies pierce quiet hours.
    fresh_code = %{
      "arrivedAt" => DateTime.from_unix!(midnight_sgt_ms - 120_000, :millisecond),
      "assessment" => %{"code" => true}
    }

    assert ProactiveCheck.quiet_hours_until_ms(
             "Asia/Singapore",
             fresh_code,
             "code",
             midnight_sgt_ms
           ) == nil

    # Unknown-age codes and junk codes MUST defer overnight.
    assert ProactiveCheck.quiet_hours_until_ms(
             "Asia/Singapore",
             next_day_due_item,
             "code",
             midnight_sgt_ms
           ) == morning_sgt_ms

    junk_fresh_code = Map.put(fresh_code, "relationship", "in_your_junk_folder")

    assert ProactiveCheck.quiet_hours_until_ms(
             "Asia/Singapore",
             junk_fresh_code,
             "code",
             midnight_sgt_ms
           ) == morning_sgt_ms

    imminent_item = %{"assessment" => %{"due" => "2026-12-10T17:30:00Z", "reversible" => true}}

    assert ProactiveCheck.quiet_hours_until_ms(
             "Asia/Singapore",
             imminent_item,
             "reserve",
             midnight_sgt_ms
           ) == nil

    # Junk and signal items never pierce quiet hours even with an imminent due timestamp.
    assert ProactiveCheck.quiet_hours_until_ms(
             "Asia/Singapore",
             Map.put(imminent_item, "relationship", "in_your_junk_folder"),
             "reserve",
             midnight_sgt_ms
           ) == morning_sgt_ms

    assert ProactiveCheck.quiet_hours_until_ms(
             "Asia/Singapore",
             imminent_item,
             "signal",
             midnight_sgt_ms
           ) == morning_sgt_ms

    irreversible_emergency = %{"assessment" => %{"due" => nil, "reversible" => false}}

    assert ProactiveCheck.quiet_hours_until_ms(
             "Asia/Singapore",
             irreversible_emergency,
             "reserve",
             midnight_sgt_ms
           ) == nil

    # Multi-day staged wakes that would land overnight shift forward to 09:00 local time.
    # Due 2026-12-14 02:00 SGT (2026-12-13T18:00:00Z): T-24h would land at 2026-12-13 02:00 SGT -> shifts to 09:00 SGT.
    due_night = "2026-12-13T18:00:00Z"
    matter = %{"id" => "night-due", "toolkit" => "gmail", "relationship" => "awaiting_your_reply"}
    assessment = %{"role" => "act", "due" => due_night, "reversible" => true}
    check_at_ms = DateTime.to_unix(~U[2026-12-12 04:00:00Z], :millisecond)

    assert ProactiveCheck.due_wake_for(matter, assessment, check_at_ms, "Asia/Singapore") ==
             DateTime.to_unix(~U[2026-12-13 01:00:00Z], :millisecond)
  end

  test "matched_prior_advice lazily resolves priorAdvice only for exact object-matched notify matters" do
    alias CommaWeb.ProactiveCheck.Screening

    test_pid = self()
    target_url = "https://github.com/acme/console/pull/707"

    unrelated =
      for i <- 1..20 do
        %{
          "id" => "m#{i}",
          "key" => "src_gh:unrelated:#{i}",
          "subject" => "Unrelated PR #{i}",
          "state" => "active",
          "decision" => "notify",
          "sourceUrl" => "https://github.com/acme/console/pull/#{i}",
          "changedAt" => "2026-12-21T08:00:00Z",
          "_entry" => %{"home_message_id" => "msg_#{i}", "decision" => %{"decision" => "notify"}}
        }
      end

    matched = %{
      "id" => "m21",
      "key" => "src_gh:target:707",
      "subject" => "PR #707 queue merge status",
      "state" => "handled",
      "decision" => "notify",
      "sourceUrl" => target_url,
      "changedAt" => "2026-12-21T10:00:00Z",
      "_entry" => %{"home_message_id" => "msg_707", "decision" => %{"decision" => "notify"}}
    }

    prep_item = %{
      "id" => "prep-1",
      "meeting_prep" => true,
      "title" => "Daily Standup",
      "excerpt" => "Agenda includes #{target_url}"
    }

    lookup_fn = fn entry ->
      send(test_pid, {:prior_advice_lookup, entry["key"]})
      {:ok, "PR #707 was already merged in the internal queue; GitHub CLOSED is expected."}
    end

    matched_advice =
      Screening.matched_prior_advice([matched | unrelated], [prep_item], lookup_fn: lookup_fn)

    assert_received {:prior_advice_lookup, "src_gh:target:707"}
    refute_received {:prior_advice_lookup, _}

    assert [
             %{
               "matterId" => "m21",
               "changedAt" => "2026-12-21T10:00:00Z",
               "priorAdvice" =>
                 "PR #707 was already merged in the internal queue; GitHub CLOSED is expected."
             }
           ] = matched_advice

    input = ProactiveCheck.attention_input([prep_item], [], [], @now, [matched | unrelated])
    [projected_matched | _] = input["matters"]

    refute Map.has_key?(projected_matched, "priorAdvice")
    refute Map.has_key?(projected_matched, "_entry")
    refute Map.has_key?(projected_matched, "key")
  end

  test "07:30 and 22:30 meeting prep skips night quiet but respects even a shorter owner window" do
    for now <- [~U[2026-12-20 23:00:00Z], ~U[2026-12-21 14:00:00Z]] do
      ms = DateTime.to_unix(now, :millisecond)

      event = %{
        "id" => "sync",
        "status" => "confirmed",
        "responseStatus" => "accepted",
        "attendeeCount" => 2,
        "summary" => "Sync",
        "start" => %{"dateTime" => DateTime.to_iso8601(DateTime.add(now, 1800))},
        "end" => %{"dateTime" => DateTime.to_iso8601(DateTime.add(now, 3600))}
      }

      [prep] = CommaWeb.ProactiveMeetingPrep.from_events([event], ms)

      imminent =
        Map.put(prep, "assessment", %{"role" => "act", "due" => event["start"]["dateTime"]})

      window = %{"from_ms" => ms, "until_ms" => ms + 600_000}

      for {item, pool} <- [{%{}, "prep"}, {imminent, "ordinary"}] do
        refute ProactiveCheck.quiet_hours_until_ms("Asia/Singapore", item, pool, ms)

        assert ProactiveCheck.quiet_hours_until_ms("Asia/Singapore", item, pool, ms,
                 quiet_window: window
               ) == window["until_ms"]
      end

      assert ProactiveCheck.quiet_hours_until_ms("Asia/Singapore", %{}, "ordinary", ms) > ms
    end
  end

  test "QuietHours.waiting_next_at schedules bounded 24h -> 48h -> nil wakeups aligned out of quiet hours and returns nil whenever an independent due_at exists" do
    alias CommaWeb.ProactiveCheck.QuietHours

    # 2026-12-20 15:00 UTC == 23:00 Asia/Shanghai (inside 22:00-09:00 quiet hours)
    night_utc = ~U[2026-12-20 15:00:00Z]
    night_ms = DateTime.to_unix(night_utc, :millisecond)

    # 1st check (waiting_checks: 0): +24h lands at 23:00 local -> aligned to 09:00 next morning (01:00 UTC on Dec 22)
    first_wake = QuietHours.waiting_next_at(0, nil, night_ms, "Asia/Shanghai")
    assert first_wake == DateTime.to_unix(~U[2026-12-22 01:00:00Z], :millisecond)

    # 2nd check (waiting_checks: 1): +48h lands at 23:00 local -> aligned to 09:00 next morning (01:00 UTC on Dec 23)
    second_wake = QuietHours.waiting_next_at(1, nil, night_ms, "Asia/Shanghai")
    assert second_wake == DateTime.to_unix(~U[2026-12-23 01:00:00Z], :millisecond)

    # 3rd check (waiting_checks: 2): bounded cap reached -> nil
    assert QuietHours.waiting_next_at(2, nil, night_ms, "Asia/Shanghai") == nil

    # Any independent due_at (earlier, equal, or later such as T+72h) suppresses silence next_at
    assert QuietHours.waiting_next_at(0, first_wake, night_ms, "Asia/Shanghai") == nil
    assert QuietHours.waiting_next_at(0, first_wake - 60_000, night_ms, "Asia/Shanghai") == nil

    assert QuietHours.waiting_next_at(0, night_ms + 72 * 3_600_000, night_ms, "Asia/Shanghai") ==
             nil
  end

  test "prior_attention_view distinguishes waiting_recheck from budget_recheck" do
    ms = &DateTime.to_unix(&1, :millisecond)
    t0 = ~U[2026-12-20 02:00:00Z]
    t_wake = ~U[2026-12-21 02:00:00Z]

    waiting_record = %MemberSourceItem{
      id: "wait-1",
      facts: %{},
      provider_ids: %{},
      attention: %{
        "outcome" => "waiting",
        "at" => ms.(t0),
        "next_at" => ms.(t_wake),
        "waiting_checks" => 0,
        "assessment" => %{"role" => "act"}
      }
    }

    waiting_prior = ProactiveCheck.view(waiting_record, ms.(t_wake))["priorAttention"]
    assert waiting_prior["wakeReason"] == "waiting_recheck"
    assert waiting_prior["waitingChecks"] == 0
    assert waiting_prior["silentHours"] == 24

    deferred_record = %MemberSourceItem{
      id: "def-1",
      facts: %{},
      provider_ids: %{},
      attention: %{
        "outcome" => "deferred",
        "at" => ms.(t0),
        "next_at" => ms.(t_wake),
        "reason" => "quiet_hours",
        "assessment" => %{"role" => "act"}
      }
    }

    deferred_prior = ProactiveCheck.view(deferred_record, ms.(t_wake))["priorAttention"]
    assert deferred_prior["wakeReason"] == "budget_recheck"
  end

  test "attention_messages keeps system and pre-contentSchema user prefix byte-identical across minutes and candidates with non-empty conversation" do
    t0 = ~U[2026-12-22 08:00:00Z]
    t1 = DateTime.add(t0, 180, :second)
    t0_ms = DateTime.to_unix(t0, :millisecond)

    home_messages = [
      %{
        "kind" => "message",
        "actor_type" => "agent",
        "created_at" => t0_ms - 30 * 60 * 1000,
        "content" => [%{"type" => "text", "text" => "Earlier proactive reminder"}]
      },
      %{
        "kind" => "message",
        "actor_type" => "user",
        "created_at" => t0_ms - 10 * 60 * 1000,
        "content" => [%{"type" => "text", "text" => "Keep an eye on release status"}]
      }
    ]

    statements = [%{"kind" => "duty", "text" => "Owns Comma proactive screening"}]
    standing_memory = [%{"kind" => "preference", "origin" => "owner", "text" => "Keep concise"}]
    desktop_focus = [%{"status" => "draft_ready", "title" => "Release checklist"}]
    member_identity = %{"name" => "Peng", "email" => "owner@example.com"}

    matters = [
      %{
        "id" => "m1",
        "subject" => "PR #8611",
        "state" => "open",
        "decision" => "notify",
        "changedAt" => "2026-12-22T07:00:00Z"
      }
    ]

    notebook = "# Comma notebook\n\n## Needs you\n\n- Check release status\n"

    item_a = %{
      "id" => "item-a",
      "app" => "Slack",
      "title" => "First mention",
      "excerpt" => "Can you approve deploy?",
      "url" => "https://team.slack.com/archives/C1/p1"
    }

    item_b = %{
      "id" => "item-b",
      "app" => "Gmail",
      "title" => "Second email",
      "excerpt" => "Invoice due tomorrow",
      "url" => "https://mail.google.com/mail/u/0/#inbox/abc"
    }

    input_a =
      ProactiveCheck.attention_input(
        [item_a],
        home_messages,
        statements,
        t0,
        matters,
        notebook,
        member_identity,
        standing_memory,
        desktop_focus
      )

    input_b =
      ProactiveCheck.attention_input(
        [item_b],
        home_messages,
        statements,
        t1,
        matters,
        notebook,
        member_identity,
        standing_memory,
        desktop_focus
      )

    assert length(input_a["conversation"]) == 2
    assert input_a["conversation"] == input_b["conversation"]
    refute Enum.any?(input_a["conversation"], &Map.has_key?(&1, "minutesAgo"))
    assert Enum.all?(input_a["conversation"], &is_binary(&1["sentAt"]))

    [
      sys_a,
      %{role: "user", content: prefix_a} = prefix_msg_a,
      %{role: "user", runtime_trailing: true, content: suffix_a}
    ] =
      CommaWeb.RecommendationRenderer.attention_messages(
        input_a,
        "zh-CN",
        "Asia/Shanghai",
        t0,
        allow_investigate: true
      )

    [
      sys_b,
      %{role: "user", content: prefix_b} = prefix_msg_b,
      %{role: "user", runtime_trailing: true, content: suffix_b}
    ] =
      CommaWeb.RecommendationRenderer.attention_messages(
        input_b,
        "zh-CN",
        "Asia/Shanghai",
        t1,
        allow_investigate: true
      )

    assert sys_a == sys_b
    assert prefix_a == prefix_b
    refute Map.has_key?(prefix_msg_a, :runtime_trailing)
    refute Map.has_key?(prefix_msg_b, :runtime_trailing)
    refute String.contains?(prefix_a, ~s("contentSchema":))
    assert String.contains?(suffix_a, ~s("contentSchema":))
    assert String.contains?(suffix_b, ~s("contentSchema":))
  end

  defp candidate(toolkit, facts) do
    item = %MemberSourceItem{
      id: "mail",
      toolkit: toolkit,
      facts: facts,
      first_seen_at: @now
    }

    %{"candidates" => [candidate]} =
      ProactiveCheck.attention_input([ProactiveCheck.view(item)], [], [], @now)

    candidate
  end
end

defmodule CommaWeb.ProactiveCacheStickinessTest do
  use Comma.DataCase, async: false

  alias CommaWeb.RecommendationRenderer

  defmodule StubGroupContext do
    @behaviour SalixAgent.GroupContext
    def list(_tenant_id), do: []
    def get(_group_id, _tenant_id), do: {:ok, %{"billing_owner" => %{}}}
  end

  defmodule RecordingLLM do
    def complete_stream(_messages, _tools, _on_delta, llm_opts) do
      if pid = Process.whereis(:proactive_cache_stickiness_recorder) do
        Agent.update(pid, fn list -> [llm_opts | list] end)
      end

      {:final, Jason.encode!(%{"ok" => true}), %{}}
    end
  end

  setup do
    {:ok, recorder} = Agent.start_link(fn -> [] end, name: :proactive_cache_stickiness_recorder)

    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    prev_gc = SystemsRuntime.get_env(:salix_agent, :group_context_mod)

    SystemsRuntime.put_env(:salix_agent, :llm, RecordingLLM)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, StubGroupContext)

    on_exit(fn ->
      if Process.alive?(recorder), do: Agent.stop(recorder)

      if is_nil(prev_llm),
        do: SystemsRuntime.delete_env(:salix_agent, :llm),
        else: SystemsRuntime.put_env(:salix_agent, :llm, prev_llm)

      if is_nil(prev_gc),
        do: SystemsRuntime.delete_env(:salix_agent, :group_context_mod),
        else: SystemsRuntime.put_env(:salix_agent, :group_context_mod, prev_gc)
    end)

    :ok
  end

  test "RecommendationRenderer sets stable prompt_cache_key per workspace and isolates prompt families" do
    tenant_id = SalixStore.Ids.new_tenant_id()

    {:ok, _profile_key} =
      SalixAgent.AccountPool.create(tenant_id, %{
        "credential_kind" => "provider_api_key",
        "source" => "openai",
        "api_key" => "sk-test-proactive-cache-sticky"
      })

    workspace = %{
      "id" => "ws_cache_sticky_1",
      "router_agent_id" => "agt_cache_sticky_1",
      "default_group_id" => "grp_cache_sticky_1",
      "salix_tenant_id" => tenant_id
    }

    profile = %{user_id: "usr_cache_sticky_1", timezone: "Asia/Shanghai"}
    model = %{"kind" => "catalog", "model" => "gpt-5.4", "allow_paid" => true}
    now = ~U[2026-12-22 08:00:00Z]

    normal_input = %{"candidates" => [%{"id" => "i1", "relationship" => "in_your_inbox"}]}

    meeting_input = %{
      "candidates" => [%{"id" => "mp:1", "relationship" => "upcoming_meeting_prep"}]
    }

    assert {:ok, %{"ok" => true}} =
             RecommendationRenderer.attention(workspace, model, profile, normal_input, 5_000,
               locale: "en",
               now: now
             )

    assert {:ok, %{"ok" => true}} =
             RecommendationRenderer.attention(workspace, model, profile, normal_input, 5_000,
               locale: "en",
               now: DateTime.add(now, 180, :second)
             )

    assert {:ok, %{"ok" => true}} =
             RecommendationRenderer.attention(workspace, model, profile, meeting_input, 5_000,
               locale: "en",
               now: now
             )

    assert {:ok, %{"ok" => true}} =
             RecommendationRenderer.brief_reminder(workspace, model, profile, %{}, 5_000,
               locale: "en",
               now: now
             )

    assert {:ok, %{"ok" => true}} =
             RecommendationRenderer.portrait(workspace, model, profile, %{}, 5_000)

    assert {:ok, %{"ok" => true}} =
             RecommendationRenderer.run_json_judgment(
               workspace,
               model,
               [%{role: "user", content: "{}"}],
               512,
               5_000,
               "morning_brief"
             )

    assert {:ok, %{"ok" => true}} =
             RecommendationRenderer.run_json_judgment(
               workspace,
               model,
               [%{role: "user", content: "{}"}],
               512,
               5_000,
               "first_audit"
             )

    recorded =
      :proactive_cache_stickiness_recorder
      |> Agent.get(&Enum.reverse/1)
      |> Enum.map(& &1["prompt_cache_key"])

    assert [att1, att2, meeting_key, brief_key, portrait_key, morning_key, audit_key] = recorded

    assert is_binary(att1) and att1 != ""
    assert att1 == att2
    assert att1 == SalixAgent.LLM.prompt_cache_key("proactive:attention:ws_cache_sticky_1")

    assert meeting_key ==
             SalixAgent.LLM.prompt_cache_key("proactive:attention:meeting:ws_cache_sticky_1")

    assert brief_key ==
             SalixAgent.LLM.prompt_cache_key("proactive:brief_reminder:ws_cache_sticky_1")

    assert portrait_key ==
             SalixAgent.LLM.prompt_cache_key("proactive:portrait:ws_cache_sticky_1")

    assert morning_key ==
             SalixAgent.LLM.prompt_cache_key("proactive:morning_brief:ws_cache_sticky_1")

    assert audit_key ==
             SalixAgent.LLM.prompt_cache_key("proactive:first_audit:ws_cache_sticky_1")

    # Every distinct prompt family must have a distinct cache key so they never evict each other.
    distinct_keys = [att1, meeting_key, brief_key, portrait_key, morning_key, audit_key]
    assert length(Enum.uniq(distinct_keys)) == length(distinct_keys)
  end
end

defmodule CommaWeb.ProactiveCheckAttributionTest do
  use SystemsClock.Case, async: true
  @moduletag :portrait_attribution

  alias CommaWeb.{
    ProactiveBriefing,
    ProactiveCheck,
    ProactiveEvidence
  }

  alias CommaWeb.ProactiveCheck.Pipeline

  @now ~U[2026-12-22 02:40:15Z]

  @url "https://acme.slack.com/archives/C01234567/p1795000001000001?thread_ts=1795000000.000001"

  defp slack_item do
    %{
      "id" => "p1",
      "url" => @url,
      "toolkit" => "slack",
      "title" => "PionRelay rollout",
      "recipient" => "U1",
      "relationship" => "posted_where_your_work_is",
      "matchedPortraitTerms" => ["PionRelay"],
      "facts" => %{"ts" => "1795000001.000001"},
      "excerpt" => passive_pr()["url"]
    }
  end

  defp thread_page(messages), do: {:ok, %{"ok" => true, "messages" => messages}}

  for mode <- [:failed, :grouped, :attachment] do
    test "Slack preserves the signal without owner text in the primary thread (#{mode})",
      do: check_thread(unquote(mode))
  end

  defp check_thread(mode) do
    current = slack_item()

    old = %{
      current
      | "id" => "p2",
        "url" => String.replace(@url, "1795", "1794"),
        "facts" => %{"ts" => "1794000001.000001"}
    }

    [matter] =
      CommaWeb.ProactiveMatters.group(if(mode == :grouped, do: [current, old], else: [current]))

    assert matter["url"] == @url

    owner = %{
      "user" => "U1",
      "ts" => "1795000001.000001",
      "text" => "",
      "files" => [%{"mimetype" => "image/png"}]
    }

    request = "请验证新方案"
    messages = [%{"user" => "U2", "ts" => "1795000000.000001", "text" => request}]
    messages = if mode == :attachment, do: messages ++ [owner], else: messages

    linked =
      ProactiveEvidence.read(ProactiveEvidence.targets(matter), fn
        :slack, url ->
          cond do
            mode == :failed ->
              {:error, :timeout}

            String.contains?(url, "1794") ->
              thread_page([%{"user" => "U1", "text" => request, "ts" => "1794000000.000001"}])

            true ->
              thread_page(messages)
          end

        :github, _ ->
          {:ok, %{"html_url" => passive_pr()["url"], "merged" => false, "state" => "open"}}
      end)

    if mode == :grouped, do: assert(Enum.count(linked, &(&1["kind"] == "slack_thread")) == 2)

    {_, research} =
      if mode == :attachment,
        do:
          ProactiveBriefing.screening_plan(
            Map.put(current, "excerpt", "https://github.com/acme/client/blob/main/check.ex"),
            5000,
            fn _ -> thread_page(messages) end
          ),
        else: {[], []}

    if mode == :attachment, do: assert(research != [])

    refute Enum.any?(linked, &(&1[:owner_thread] == @url))
    update = "PionRelay needs validation. [Thread](#{@url})"

    assert {:ok, {:settle, "signal", %{"message" => ^update}}} =
             ProactiveCheck.decide(
               signal("portrait", update),
               Map.put(matter, "linked", linked),
               @now,
               [],
               research: research
             )
  end

  test "a short owner acknowledgment counts as participation without a text match" do
    item = Map.delete(slack_item(), "excerpt")

    linked =
      ProactiveEvidence.read(ProactiveEvidence.targets(item), fn :slack, _ ->
        thread_page([%{"user" => "U1", "ts" => "1795000000.000001", "text" => "收到"}])
      end)

    update = "The rollout is ready for validation."

    assert {:ok, {:settle, "signal", %{"message" => ^update}}} =
             ProactiveCheck.decide(
               signal("portrait", update),
               Map.put(item, "linked", linked),
               @now,
               []
             )
  end

  test "the model receives only the display fields from a linked thread" do
    item = slack_item() |> Map.delete("excerpt")
    targets = ProactiveEvidence.targets(item)

    [thread] =
      ProactiveEvidence.read(targets, fn :slack, _ ->
        thread_page([%{"user" => "U1", "ts" => "1795000000.000001", "text" => "Rollout"}])
      end)

    input = ProactiveCheck.attention_input([Map.put(item, "linked", [thread])], [], [], @now)

    assert hd(input["candidates"])["linked"] == [
             Map.take(
               thread,
               ~w(kind replies owner_replied owner_in_thread human_participants latest starter)
             )
           ]
  end

  defp signal(link, message) do
    %{
      "id" => "p1",
      "decision" => "signal",
      "link" => link,
      "role" => "reference",
      "reason" => message,
      "message" => message,
      "cost" => "",
      "code" => false
    }
  end

  defp passive_pr do
    %{
      "id" => "p1",
      "toolkit" => "github",
      "relationship" => "open_in_your_repo",
      "url" => "https://github.com/acme/client/pull/42",
      "title" => "Use PionRelay for mesh",
      "facts" => %{"number" => 42}
    }
  end

  for link <- ~w(portrait named) do
    test "a passive PR signal with link=#{link} retains the verified update without a handoff" do
      pr = passive_pr()
      update = "The PionRelay change [closed](#{pr["url"]}) before rollout."

      linked = [
        %{"kind" => "github_pull_request", "url" => pr["url"] <> "1", "merged" => true},
        %{"kind" => "github_pull_request", "url" => pr["url"], "state" => "closed"}
      ]

      ports = %{clock: %{at: @now}, llm: fn _, _ -> {:ok, signal(unquote(link), update)} end}

      assert {{_, {:ok, {:settle, "signal", assessment}}}, %{rounds: 1}} =
               Pipeline.screen_one(
                 Map.put(pr, "linked", linked),
                 %{locale: "en"},
                 ports,
                 ["PionRelay"]
               )

      assert assessment["message"] == update
      assert assessment["reason"] == update
      assert assessment["link"] == unquote(link)
    end
  end

  test "owner relationships and action requests keep their messages" do
    text = "Review the migration plan."

    for rel <- ~w(authored_by_you review_requested_from_you mentioned_you assigned_to_you) do
      assert {:ok, {:settle, "signal", %{"message" => ^text}}} =
               ProactiveCheck.decide(
                 signal("named", text),
                 Map.put(passive_pr(), "relationship", rel),
                 @now,
                 []
               )
    end

    action = %{signal("named", text) | "role" => "act", "decision" => "ask"}
    assert {:ok, {:handoff, _, ^text}} = ProactiveCheck.decide(action, passive_pr(), @now, [])
  end

  test "a signal keeps the assessed role, deadline and earlier matter" do
    prior = %{"id" => "m1", "key" => "rollout", "subject" => "PionRelay"}
    due = "2026-12-23T09:00:00Z"

    answer =
      signal("conversation", "QA will check the rollout tomorrow.")
      |> Map.merge(%{
        "role" => "waiting",
        "cost" => "Release delay",
        "due" => due,
        "continues" => "m1"
      })

    for matter <- [passive_pr(), slack_item()] do
      assert {:ok, {:settle, "signal", assessment}} =
               ProactiveCheck.decide(answer, matter, @now, [prior])

      assert %{
               "role" => "waiting",
               "link" => "conversation",
               "cost" => "Release delay",
               "due" => ^due,
               "continues" => %{"key" => "rollout"}
             } = assessment
    end
  end

  test "thread speakers use verified Slack identity even without names" do
    messages =
      for {user, i} <- Enum.with_index(["U1", "U2", "U3", nil]),
          do: %{"user" => user, "ts" => "#{i}.000001", "text" => "Check #{i}"}

    formatted =
      ProactiveBriefing.format_thread_messages(messages, %{"recipient" => "U1"})

    assert Enum.map(formatted, & &1["speaker"]) == ~w(owner other other unknown)
    assert Enum.uniq_by(formatted, & &1["author"]) == formatted

    assert Enum.all?(
             ProactiveBriefing.format_thread_messages(messages, %{}),
             &(&1["speaker"] == "unknown")
           )
  end

  test "an unattributed thread stays one excerpt and cannot establish owner participation" do
    item =
      slack_item()
      |> Map.delete("recipient")
      |> Map.put("excerpt", "https://github.com/acme/client/blob/main/check.ex")

    messages = [
      %{"user" => "U1", "ts" => "1795000000.000001", "text" => "Please verify"},
      %{"user" => "U2", "ts" => "1795000001.000001", "text" => "Release cleared"}
    ]

    {_, findings} =
      ProactiveBriefing.screening_plan(item, 5000, fn _ -> thread_page(messages) end)

    assert [%{"matches" => [%{"speaker" => "unknown", "snippet" => excerpt}]}] = findings
    assert excerpt =~ "Please verify"
    assert excerpt =~ "Release cleared"
  end

  test "linked and researched Slack replies identify the speaker independently of the request" do
    matter =
      Map.put(slack_item(), "excerpt", "https://github.com/acme/client/blob/main/check.ex")

    request = "最好能模拟验证一下"

    for {user, body, speaker, owner_thread} <- [
          {"U1", request, "owner", @url},
          {"U2", request, "other", nil},
          {"U1", String.duplicate("Context ", 60) <> request, "owner", @url}
        ] do
      page =
        thread_page([
          %{"user" => "U2", "ts" => "1795000000.000001", "text" => "Rollout"},
          %{"user" => user, "ts" => "1795000001.000001", "text" => body}
        ])

      targets = ProactiveEvidence.targets(matter)
      [thread] = ProactiveEvidence.read(targets, fn :slack, _ -> page end)
      assert thread[:owner_thread] == owner_thread

      {_, findings} = ProactiveBriefing.screening_plan(matter, 5000, fn _ -> page end)
      assert List.last(hd(findings)["matches"])["speaker"] == speaker
    end
  end
end
