defmodule CommaWeb.RecommendationSourceCollectorTest do
  use SystemsClock.Case, async: false

  alias CommaWeb.RecommendationSourceCollector

  test "collection without member_user_id fails closed with member_identity_required" do
    assert {:ok, %{facts: [], failures: [failure]}} =
             RecommendationSourceCollector.collect(workspace(), [source("gmail", "ca-gmail")])

    assert failure["sourceId"] == "ca-gmail"
    assert failure["class"] == "identity"
    assert failure["message"] =~ "member_identity_required"
  end

  test "a member fact structurally bounds oversized data and retains only visible URL evidence" do
    source = %{"appId" => "linear", "appName" => "Linear", "connectionId" => "ca-linear"}
    now = SystemsClock.utc_now()
    visible = "https://linear.app/team/issue/ENG-1"
    dropped = "https://linear.app/team/issue/ENG-999"

    data = %{
      "issues" => %{
        "nodes" => [
          %{"title" => "First", "url" => visible, "description" => String.duplicate("a", 500)}
          | for n <- 2..40 do
              %{
                "title" => "Issue #{n} " <> String.duplicate("x", 800),
                "url" => if(n == 40, do: dropped, else: "https://linear.app/team/issue/ENG-#{n}")
              }
            end
        ]
      }
    }

    assert {:ok, fact, [:member_source_truncated]} =
             RecommendationSourceCollector.member_fact(
               source,
               data,
               %{"provider_user_id" => "u1"},
               now
             )

    encoded = Jason.encode!(fact["data"])
    assert byte_size(encoded) < fact["bound"]["originalBytes"]
    assert fact["bound"]["truncated"] == true
    assert fact["bound"]["dropped"] > 0
    assert encoded =~ visible
    refute encoded =~ dropped
    evidence = Comma.Recommendations.source_evidence([fact])
    assert visible in evidence["ca-linear"]
    refute dropped in evidence["ca-linear"]
  end

  test "a member fact keeps every record's link and IDs outside the byte bound" do
    source = %{"appId" => "outlook", "appName" => "Outlook", "connectionId" => "ms-mail"}
    now = SystemsClock.utc_now()

    # Graph message IDs run to about 150 characters, and each link repeats one.
    mail = fn n, subject ->
      id = "AQMkADAwATM0MDAAMS1iNTcw" <> String.duplicate("A", 120) <> "#{1000 + n}"

      %{
        "messageId" => id,
        "threadId" => "AQMkADAwATM0MDAAMS1" <> String.duplicate("B", 96) <> "#{1000 + n}",
        "subject" => subject,
        "sender" => "sender#{n}@example.com",
        "messageTimestamp" => "2026-10-19T08:00:00Z",
        "webUrl" => "https://outlook.live.com/owa/?ItemID=#{URI.encode_www_form(id)}&exvsurl=1"
      }
    end

    messages = for n <- 1..40, do: mail.(n, "Matter #{n}")
    data = %{"messages" => messages, "memberRelation" => "your_recent_inbox"}

    assert {:ok, fact, []} = RecommendationSourceCollector.member_fact(source, data, %{}, now)
    assert fact["data"] == data
    assert %{"truncated" => false, "kept" => 40, "dropped" => 0} = fact["bound"]

    # Facts beyond the bound still drop from the tail. Each kept record keeps its
    # identity, and the source reports the cut as a partial read.
    long = for n <- 1..40, do: mail.(n, "Matter #{n} " <> String.duplicate("x", 600))
    data = %{"messages" => long, "memberRelation" => "your_recent_inbox"}

    assert {:ok, fact, [:member_source_truncated]} =
             RecommendationSourceCollector.member_fact(source, data, %{}, now)

    kept = get_in(fact["data"], ["value", "messages"])
    whole = 40 - fact["bound"]["dropped"]
    assert whole in 1..39
    assert Enum.take(kept, whole) == Enum.take(long, whole)

    # No partial tail record survives: every kept record stays intact so shifting
    # the byte boundary never drifts a record's facts or fingerprint.
    assert kept == Enum.take(long, whole)
  end

  test "Slack member collection keeps direct messages, thread replies, and buried mentions intact when bot mentions carry multi-kilobyte text" do
    now = ~U[2026-11-20 02:45:00Z]
    slack_source = %{"appId" => "slack", "appName" => "Slack", "connectionId" => "slack-member"}

    mentions =
      for i <- 1..27 do
        text =
          if i <= 10 do
            String.duplicate("诊断日志输出行 #{i} — build step output details.\n", 80) <>
              "<@UME1> 请确认发布第 #{i} 批次"
          else
            "<@UME1> review item #{i}"
          end

        %{
          "text" => text,
          "user" => "UBOT#{i}",
          "username" => "bot-#{i}",
          "ts" => "1795140#{String.pad_leading("#{i}", 3, "0")}.000100",
          "channel" => %{"id" => "C100"},
          "permalink" => "https://team.slack.com/archives/C100/p1795140#{i}"
        }
      end

    direct =
      for d <- 1..2 do
        %{
          "text" => "私信确认事项 #{d}：今天能批一下吗？",
          "user" => "UDM#{d}",
          "username" => "colleague-#{d}",
          "ts" => "1795130#{String.pad_leading("#{d}", 3, "0")}.000100",
          "channel" => %{"id" => "D#{d}", "is_im" => true},
          "permalink" => "https://team.slack.com/archives/D#{d}/p1795130#{d}"
        }
      end

    threads =
      for t <- 1..20 do
        text =
          if t == 20,
            do: "PR #6140 已合并上线，无需继续跟进",
            else: "参与线程回复 #{t}：" <> String.duplicate("上下文说明", 40)

        %{
          "text" => text,
          "user" => "UTH#{t}",
          "username" => "peer-#{t}",
          "ts" => "1795120#{String.pad_leading("#{t}", 3, "0")}.000100",
          "channel" => %{"id" => "C200"},
          "permalink" =>
            "https://team.slack.com/archives/C200/p1795120#{t}?thread_ts=1795100#{String.pad_leading("#{t}", 3, "0")}.000100"
        }
      end

    request = fn "GET", url, _opts ->
      uri = URI.parse(url)
      params = URI.decode_query(uri.query || "")

      case {uri.path, params["query"]} do
        {"/api/auth.test", _} ->
          {:ok, %{"ok" => true, "user_id" => "UME1", "team_id" => "T1"}}

        {"/api/search.messages", "<@UME1>" <> _} ->
          {:ok,
           %{"ok" => true, "messages" => %{"matches" => mentions, "paging" => %{"pages" => 1}}}}

        {"/api/search.messages", "to:me" <> _} ->
          {:ok,
           %{"ok" => true, "messages" => %{"matches" => direct, "paging" => %{"pages" => 1}}}}

        {"/api/search.messages", "is:thread" <> _} ->
          {:ok,
           %{"ok" => true, "messages" => %{"matches" => threads, "paging" => %{"pages" => 1}}}}

        {"/api/search.messages", "from:<@UME1>" <> _} ->
          {:ok, %{"ok" => true, "messages" => %{"matches" => [], "paging" => %{"pages" => 1}}}}

        {"/api/users.info", _} ->
          {:ok, %{"ok" => true, "user" => %{"name" => "peng", "profile" => %{}}}}

        {"/api/conversations.info", _} ->
          {:ok,
           %{
             "ok" => true,
             "channel" => %{
               "id" => params["channel"],
               "name" => "eng",
               "is_channel" => true,
               "is_private" => false
             }
           }}
      end
    end

    assert {:ok, data, subject} = CommaWeb.RecommendationSlackMemberSource.read(request, now)

    first_relations =
      data["messages"]["matches"] |> Enum.take(3) |> Enum.map(& &1["memberRelation"])

    assert first_relations == ~w(mentioned_you direct_message_to_you replied_in_your_thread)

    assert {:ok, fact, []} =
             RecommendationSourceCollector.member_fact(slack_source, data, subject, now)

    assert %{"truncated" => false, "kept" => 49, "dropped" => 0} = fact["bound"]

    candidates = CommaWeb.MemberSourceIngest.items([fact])["slack-member"]
    assert length(candidates) == 49

    by_rel = Enum.group_by(candidates, & &1["relationship"])
    assert length(by_rel["mentioned_you"]) == 27
    assert length(by_rel["direct_message_to_you"]) == 2
    assert length(by_rel["replied_in_your_thread"]) == 20

    buried_first =
      Enum.find(candidates, &(&1["url"] == "https://team.slack.com/archives/C100/p17951401"))

    assert buried_first["title"] =~ "请确认发布第 1 批次"
    assert buried_first["excerpt"] =~ "请确认发布第 1 批次"

    merged_reply =
      Enum.find(
        candidates,
        &(&1["url"] ==
            "https://team.slack.com/archives/C200/p179512020?thread_ts=1795100020.000100")
      )

    assert merged_reply["excerpt"] =~ "PR #6140 已合并上线"
  end

  test "a Slack mention also posted where the member's work is keeps its relation and full text" do
    now = ~U[2026-11-20 02:45:00Z]
    long = String.duplicate("Release log line. ", 40) <> "<@UME1> please approve release 42."
    assert String.length(long) > 700
    first = slack_match("1", "<@UME1> short note")
    buried = slack_match("2", long)

    request =
      slack_request(%{"<@UME1>" => [first, buried], "in:#releases" => [buried]})

    assert {:ok, data, _subject} =
             CommaWeb.RecommendationSlackMemberSource.read(request, now, nil,
               targets: %{"channels" => ["releases"]}
             )

    matches = data["messages"]["matches"]
    assert [match] = Enum.filter(matches, &(&1["permalink"] == buried["permalink"]))
    assert match["memberRelation"] == "mentioned_you"
    assert match["text"] == long
  end

  test "a Slack mention at the end of one long line keeps the mention after the preamble" do
    now = ~U[2026-11-20 02:45:00Z]
    long = "Report header\n" <> String.duplicate("a", 1_500) <> "<@UME1> please approve"
    request = slack_request(%{"<@UME1>" => [slack_match("1", long)]})

    assert {:ok, data, _subject} = CommaWeb.RecommendationSlackMemberSource.read(request, now)
    assert [%{"text" => text}] = data["messages"]["matches"]
    assert String.length(text) <= 1_200
    assert [head, tail] = String.split(text, "\n…\n")
    assert head == String.slice(long, 0, String.length(head))
    # The tail is the message's end, apart from the head.
    assert String.ends_with?(tail, "<@UME1> please approve")
    assert String.ends_with?(long, tail)
    assert String.length(head) + String.length(tail) <= String.length(long)
  end

  test "Slack read drops mentions, 1:1 DMs, and targeted threads after the member already replied, while keeping newer follow-ups" do
    now = ~U[2026-11-20 02:45:00Z]

    replied_thread_mention = %{
      "text" => "<@UME1> should empty project go into PR #6368?",
      "user" => "U_PEER",
      "username" => "peer",
      "ts" => "1795100100.000100",
      "channel" => %{"id" => "C_APP", "name" => "comma-app"},
      "permalink" =>
        "https://team.slack.com/archives/C_APP/p1795100100000100?thread_ts=1795100000.000100"
    }

    own_thread_reply = %{
      "text" => "Skip empty project for now",
      "user" => "UME1",
      "username" => "me",
      "ts" => "1795100200.000100",
      "channel" => %{"id" => "C_APP", "name" => "comma-app"},
      "permalink" =>
        "https://team.slack.com/archives/C_APP/p1795100200000100?thread_ts=1795100000.000100"
    }

    replied_root_mention = %{
      "text" => "<@UME1> please confirm the release window",
      "user" => "U_PEER",
      "username" => "peer",
      "ts" => "1795100300.000100",
      "channel" => %{"id" => "C_APP", "name" => "comma-app"},
      "permalink" => "https://team.slack.com/archives/C_APP/p1795100300000100"
    }

    own_reply_to_root = %{
      "text" => "Confirmed for 10:00",
      "user" => "UME1",
      "username" => "me",
      "ts" => "1795100400.000100",
      "channel" => %{"id" => "C_APP", "name" => "comma-app"},
      "permalink" =>
        "https://team.slack.com/archives/C_APP/p1795100400000100?thread_ts=1795100300.000100"
    }

    followup_after_reply = %{
      "text" => "<@UME1> one more question after your reply?",
      "user" => "U_PEER",
      "username" => "peer",
      "ts" => "1795100500.000100",
      "channel" => %{"id" => "C_APP", "name" => "comma-app"},
      "permalink" =>
        "https://team.slack.com/archives/C_APP/p1795100500000100?thread_ts=1795100300.000100"
    }

    replied_dm = %{
      "text" => "Can we move standup?",
      "user" => "U_PEER",
      "username" => "peer",
      "ts" => "1795100600.000100",
      "channel" => %{"id" => "D_DONE", "is_im" => true},
      "permalink" => "https://team.slack.com/archives/D_DONE/p1795100600000100"
    }

    own_dm_reply = %{
      "text" => "Sure, 11am works",
      "user" => "UME1",
      "username" => "me",
      "ts" => "1795100700.000100",
      "channel" => %{"id" => "D_DONE", "is_im" => true},
      "permalink" => "https://team.slack.com/archives/D_DONE/p1795100700000100"
    }

    open_dm = %{
      "text" => "Are you free to review this?",
      "user" => "U_PEER2",
      "username" => "alex",
      "ts" => "1795100800.000100",
      "channel" => %{"id" => "D_OPEN", "is_im" => true},
      "permalink" => "https://team.slack.com/archives/D_OPEN/p1795100800000100"
    }

    targeted_closed_ask = %{
      "text" => "Can someone approve the staging cutover?",
      "user" => "U_PEER",
      "username" => "peer",
      "ts" => "1795100900.000100",
      "channel" => %{"id" => "C_REL", "name" => "releases"},
      "permalink" =>
        "https://team.slack.com/archives/C_REL/p1795100900000100?thread_ts=1795100900.000100"
    }

    targeted_own_latest = %{
      "text" => "Approved and merged",
      "user" => "UME1",
      "username" => "me",
      "ts" => "1795101000.000100",
      "channel" => %{"id" => "C_REL", "name" => "releases"},
      "permalink" =>
        "https://team.slack.com/archives/C_REL/p1795101000000100?thread_ts=1795100900.000100"
    }

    mpim_mention = %{
      "text" => "<@UME1> please sign off on the vendor quote",
      "user" => "U_PEER2",
      "username" => "alex",
      "ts" => "1795101100.000100",
      "channel" => %{"id" => "G_GROUP", "is_mpim" => true},
      "permalink" => "https://team.slack.com/archives/G_GROUP/p1795101100000100"
    }

    own_unrelated_mpim_msg = %{
      "text" => "Lunch at 12:30?",
      "user" => "UME1",
      "username" => "me",
      "ts" => "1795101200.000100",
      "channel" => %{"id" => "G_GROUP", "is_mpim" => true},
      "permalink" => "https://team.slack.com/archives/G_GROUP/p1795101200000100"
    }

    request =
      slack_request(%{
        "<@UME1>" => [
          mpim_mention,
          followup_after_reply,
          replied_root_mention,
          replied_thread_mention
        ],
        "to:me" => [open_dm, replied_dm],
        "is:thread" => [own_thread_reply, replied_thread_mention],
        "from:<@UME1>" => [
          own_unrelated_mpim_msg,
          own_dm_reply,
          own_reply_to_root,
          own_thread_reply
        ],
        "in:#releases" => [targeted_own_latest, targeted_closed_ask]
      })

    assert {:ok, data, _subject} =
             CommaWeb.RecommendationSlackMemberSource.read(request, now, nil,
               targets: %{"channels" => ["releases"]}
             )

    permalinks = Enum.map(data["messages"]["matches"], & &1["permalink"])
    refute replied_thread_mention["permalink"] in permalinks
    refute replied_root_mention["permalink"] in permalinks
    refute replied_dm["permalink"] in permalinks
    refute targeted_closed_ask["permalink"] in permalinks
    assert followup_after_reply["permalink"] in permalinks
    assert open_dm["permalink"] in permalinks
    assert mpim_mention["permalink"] in permalinks
  end

  test "unrelated Outlook mail or calendar churn does not drift surviving items' context or prompt_context" do
    source = %{"appId" => "outlook", "appName" => "Outlook", "connectionId" => "ms-mail"}
    now = ~U[2026-11-25 08:30:00Z]

    mail = fn n ->
      id = "msg-#{n}"

      body =
        "Apple Developer invite #{n}. " <> String.duplicate("Details about access and role. ", 50)

      %{
        "messageId" => id,
        "threadId" => "thread-#{n}",
        "subject" => "Invite #{n}",
        "sender" => "noreply@example.com",
        "messageTimestamp" => "2026-11-25T02:23:43Z",
        "webUrl" => "https://outlook.office365.com/owa/?ItemID=#{id}",
        "context" =>
          CommaWeb.RecommendationSourceContext.attach(%{"body" => body}, ["body"])["context"]
          |> Map.put("attachments", "unread")
      }
    end

    event = fn n ->
      %{
        "id" => "evt-#{n}",
        "subject" => "Standup #{n}",
        "webUrl" => "https://outlook.office365.com/owa/?itemid=evt-#{n}",
        "context" =>
          CommaWeb.RecommendationSourceContext.attach(%{"bodyPreview" => "Room #{n}"}, [
            "bodyPreview"
          ])["context"]
      }
    end

    data_before = %{
      "messages" => Enum.map(1..40, mail),
      "items" => Enum.map(1..20, event),
      "memberRelation" => "your_recent_inbox_and_upcoming_events"
    }

    # One new mail arrives and one calendar event passes `now`.
    data_after = %{
      "messages" => [mail.(41) | Enum.map(1..40, mail)],
      "items" => Enum.map(2..20, event),
      "memberRelation" => "your_recent_inbox_and_upcoming_events"
    }

    assert {:ok, fact_before, []} =
             RecommendationSourceCollector.member_fact(source, data_before, %{}, now)

    assert {:ok, fact_after, []} =
             RecommendationSourceCollector.member_fact(source, data_after, %{}, now)

    items_before =
      Map.new(CommaWeb.MemberSourceIngest.items([fact_before])["ms-mail"], &{&1["url"], &1})

    items_after =
      Map.new(CommaWeb.MemberSourceIngest.items([fact_after])["ms-mail"], &{&1["url"], &1})

    for n <- 1..40 do
      url = "https://outlook.office365.com/owa/?ItemID=msg-#{n}"
      assert items_before[url] == items_after[url]
      assert items_before[url]["context"]["attachments"] == "unread"
    end
  end

  test "unrelated long multi-byte Slack messages do not drift surviving items' excerpt or Routine budget" do
    source = %{"appId" => "slack", "appName" => "Slack", "connectionId" => "slack-cjk"}
    now = ~U[2026-11-25 08:30:00Z]

    long_match = fn n ->
      text =
        "第#{n}条中文长消息：" <> String.duplicate("这是一段用于验证多字节消息体稳定性的上下文内容。", 48)

      %{
        "text" => text,
        "ts" => "1795140#{String.pad_leading("#{n}", 3, "0")}.000100",
        "permalink" => "https://team.slack.com/archives/C100/p1795140#{n}",
        "memberRelation" => "mentioned_you"
      }
    end

    # 70 long CJK messages exceed 196,608 encoded bytes; adding 10 more must not
    # alter the stored excerpt or prompt_context of surviving messages.
    before_matches = Enum.map(1..70, long_match)
    after_matches = Enum.map(1..80, long_match)

    assert {:ok, fact_before, []} =
             RecommendationSourceCollector.member_fact(
               source,
               %{
                 "messages" => %{"matches" => before_matches},
                 "memberRelation" => "involves_you"
               },
               %{"provider_user_id" => "UME1"},
               now
             )

    assert {:ok, fact_after, []} =
             RecommendationSourceCollector.member_fact(
               source,
               %{"messages" => %{"matches" => after_matches}, "memberRelation" => "involves_you"},
               %{"provider_user_id" => "UME1"},
               now
             )

    items_before =
      Map.new(CommaWeb.MemberSourceIngest.items([fact_before])["slack-cjk"], &{&1["url"], &1})

    items_after =
      Map.new(CommaWeb.MemberSourceIngest.items([fact_after])["slack-cjk"], &{&1["url"], &1})

    for n <- 1..70 do
      url = "https://team.slack.com/archives/C100/p1795140#{n}"
      assert items_before[url] == items_after[url]
    end

    # Routine model_candidates still bounds total per-source excerpt bytes to 196,608.
    context =
      Comma.RecommendationDraft.prepare(
        [fact_after],
        Comma.Recommendations.source_evidence([fact_after]),
        "member"
      )

    model_candidates = Comma.RecommendationMemberSelection.model_candidates(context)

    total_excerpt_bytes =
      Enum.reduce(model_candidates, 0, fn item, acc ->
        acc + max(byte_size(Jason.encode!(item["excerpt"] || "")) - 2, 0)
      end)

    assert total_excerpt_bytes <= 196_608
  end

  test "member_fact bounds expanded memberLane messages into remaining bytes without flipping primary truncation" do
    now = ~U[2026-12-15 10:00:00Z]
    pad = String.duplicate("a", 400)

    primary =
      for n <- 1..38 do
        %{
          "messageId" => "in-#{n}",
          "threadId" => "t-in-#{n}",
          "subject" => "Inbox #{n} #{pad}",
          "sender" => "a@example.com",
          "messageTimestamp" => "2026-12-15T09:00:00Z",
          "webUrl" => "https://outlook.office.com/mail/in-#{n}"
        }
      end

    junk = %{
      "messageId" => "j-1",
      "threadId" => "t-j-1",
      "subject" => "Junk",
      "sender" => "j@example.com",
      "messageTimestamp" => "2026-12-15T09:00:00Z",
      "webUrl" => "https://outlook.office.com/mail/j-1",
      "memberRelation" => "in_your_junk_folder"
    }

    extra =
      for n <- 1..15 do
        %{
          "messageId" => "ex-#{n}",
          "threadId" => "t-ex-#{n}",
          "subject" => "Folder #{n} #{pad}",
          "sender" => "b@example.com",
          "messageTimestamp" => "2026-12-15T09:30:00Z",
          "webUrl" => "https://outlook.office.com/mail/ex-#{n}",
          "memberRelation" =>
            if(n == 1, do: "replied_in_your_thread", else: "in_your_mail_folder"),
          "memberLane" => if(n == 1, do: "outlook_sent_replies", else: "outlook_folders")
        }
      end

    data = %{
      "messages" => primary ++ extra ++ [junk],
      "items" => [],
      "memberRelation" => "your_recent_inbox_and_upcoming_events",
      source_lanes: ~w(outlook_sent_replies outlook_folders)
    }

    assert {:ok, fact, []} =
             RecommendationSourceCollector.member_fact(
               source("outlook", "ca-out"),
               data,
               %{"provider_user_id" => "u1"},
               now
             )

    assert fact["bound"]["truncated"] == false
    assert fact["bound"]["dropped"] == 0
    assert fact["bound"]["extraKept"] >= 1
    assert fact["bound"]["extraDropped"] >= 1
    assert fact["lanes"] == ~w(outlook_sent_replies outlook_folders)

    ids = Enum.map(fact["data"]["messages"], & &1["messageId"])
    assert "in-38" in ids
    assert "ex-1" in ids
    assert List.last(ids) == "j-1"
    refute Enum.any?(fact["data"]["messages"], &Map.has_key?(&1, "memberLane"))

    # Paired ~9 -> ~10 boundary test: primary at exactly 20,000 bytes stays identical
    # (bound, warnings, and same-thread junk survival) when an extra message does not fit.
    make_msg = fn id, thread, subj, rel, extra? ->
      base = %{
        "messageId" => id,
        "threadId" => thread,
        "subject" => subj,
        "sender" => "a@example.com",
        "messageTimestamp" => "2026-12-15T09:00:00Z",
        "webUrl" => "https://outlook.office.com/mail/#{id}"
      }

      base = if rel, do: Map.put(base, "memberRelation", rel), else: base
      if extra?, do: Map.put(base, "memberLane", "outlook_folders"), else: base
    end

    inbox8 =
      for n <- 1..8, do: make_msg.("p-#{n}", "tp-#{n}", String.duplicate("x", 2_000), nil, false)

    junk9 = make_msg.("p-9", "tp-shared", "J", "in_your_junk_folder", false)

    base_only = %{
      "messages" => inbox8 ++ [junk9],
      "items" => [],
      "memberRelation" => "your_recent_inbox_and_upcoming_events"
    }

    assert {:ok, probe_fact, []} =
             RecommendationSourceCollector.member_fact(
               source("outlook", "ca-out"),
               base_only,
               %{},
               now
             )

    gap = 20_000 - probe_fact["bound"]["originalBytes"]
    assert gap > 0
    junk9_exact = %{junk9 | "subject" => "J" <> String.duplicate("z", gap)}
    exact_primary = %{base_only | "messages" => inbox8 ++ [junk9_exact]}

    extra_overflow = make_msg.("ex-big", "tp-shared", "Newer", "in_your_mail_folder", true)
    exact_with_extra = %{exact_primary | "messages" => inbox8 ++ [extra_overflow, junk9_exact]}

    assert {:ok, f_without, w_without} =
             RecommendationSourceCollector.member_fact(
               source("outlook", "ca-out"),
               exact_primary,
               %{},
               now
             )

    assert {:ok, f_with, w_with} =
             RecommendationSourceCollector.member_fact(
               source("outlook", "ca-out"),
               exact_with_extra,
               %{},
               now
             )

    assert f_without["bound"]["originalBytes"] == 20_000
    assert f_with["bound"]["originalBytes"] == 20_000
    assert f_with["bound"]["truncated"] == false
    assert f_with["bound"]["dropped"] == 0
    assert f_with["bound"]["extraKept"] == 0
    assert f_with["bound"]["extraDropped"] == 1
    assert w_without == []
    assert w_with == []

    assert Enum.map(f_with["data"]["messages"], & &1["messageId"]) ==
             Enum.map(f_without["data"]["messages"], & &1["messageId"])

    # When extra fits, it supersedes strictly older same-thread inbox and same-thread junk post-pack.
    small_inbox = make_msg.("in-old", "t-sup", "Old", nil, false)
    small_junk = make_msg.("j-dup", "t-sup", "Junk", "in_your_junk_folder", false)

    small_extra =
      make_msg.("ex-new", "t-sup", "New", "in_your_mail_folder", true)
      |> Map.put("messageTimestamp", "2026-12-15T10:00:00Z")

    assert {:ok, f_fit, []} =
             RecommendationSourceCollector.member_fact(
               source("outlook", "ca-out"),
               %{base_only | "messages" => [small_inbox, small_extra, small_junk]},
               %{},
               now
             )

    assert Enum.map(f_fit["data"]["messages"], & &1["messageId"]) == ["ex-new"]

    # Exact byte fit check: 1 extra fits at <= 20,000 tokenized bytes, 1 byte over is dropped.
    small_pad = make_msg.("p-1", "tp-1", String.duplicate("x", 100), nil, false)
    ex_probe = make_msg.("ex-1", "te-1", "E", "in_your_mail_folder", true)

    ex_probe_bytes =
      byte_size(
        Jason.encode!(
          ex_probe
          |> Map.delete("memberLane")
          |> Map.drop(~w(id messageId threadId))
          |> Map.put("webUrl", "~2")
        )
      )

    assert {:ok, f_one, []} =
             RecommendationSourceCollector.member_fact(
               source("outlook", "ca-out"),
               %{base_only | "messages" => [small_pad]},
               %{},
               now
             )

    exact_gap = 20_000 - f_one["bound"]["originalBytes"] - 1 - ex_probe_bytes
    assert exact_gap > 0
    ex_exact = %{ex_probe | "subject" => "E" <> String.duplicate("y", exact_gap)}
    ex_over = %{ex_probe | "subject" => "E" <> String.duplicate("y", exact_gap + 1)}

    assert {:ok, f_exact, []} =
             RecommendationSourceCollector.member_fact(
               source("outlook", "ca-out"),
               %{base_only | "messages" => [small_pad, ex_exact]},
               %{},
               now
             )

    assert f_exact["bound"]["extraKept"] == 1
    assert f_exact["bound"]["extraDropped"] == 0

    retokenized =
      f_exact["data"]
      |> Map.update!("messages", fn msgs ->
        msgs
        |> Enum.with_index(1)
        |> Enum.map(fn {m, i} ->
          m |> Map.drop(~w(id messageId threadId)) |> Map.put("webUrl", "~#{i}")
        end)
      end)

    assert byte_size(Jason.encode!(retokenized)) == 20_000

    assert {:ok, f_over, []} =
             RecommendationSourceCollector.member_fact(
               source("outlook", "ca-out"),
               %{base_only | "messages" => [small_pad, ex_over]},
               %{},
               now
             )

    assert f_over["bound"]["extraKept"] == 0
    assert f_over["bound"]["extraDropped"] == 1

    # Empty-subject extra (unselectable downstream) must NOT supersede an older Inbox item.
    blank_extra = %{small_extra | "messageId" => "ex-blank", "subject" => "   "}

    assert {:ok, f_blank, []} =
             RecommendationSourceCollector.member_fact(
               source("outlook", "ca-out"),
               %{base_only | "messages" => [small_inbox, blank_extra]},
               %{},
               now
             )

    assert "in-old" in Enum.map(f_blank["data"]["messages"], & &1["messageId"])
  end

  defp slack_match(id, text) do
    %{
      "text" => text,
      "user" => "UBOT#{id}",
      "username" => "bot-#{id}",
      "ts" => "1795140#{String.pad_leading(id, 3, "0")}.000100",
      "channel" => %{"id" => "C100"},
      "permalink" => "https://team.slack.com/archives/C100/p1795140#{id}"
    }
  end

  # Slack's search answers each query that starts with a key of `results`.
  defp slack_request(results) do
    fn "GET", url, _opts ->
      uri = URI.parse(url)
      params = URI.decode_query(uri.query || "")

      case uri.path do
        "/api/auth.test" ->
          {:ok, %{"ok" => true, "user_id" => "UME1", "team_id" => "T1"}}

        "/api/search.messages" ->
          matches =
            Enum.find_value(results, [], fn {prefix, matches} ->
              if String.starts_with?(params["query"], prefix), do: matches
            end)

          {:ok,
           %{"ok" => true, "messages" => %{"matches" => matches, "paging" => %{"pages" => 1}}}}

        "/api/users.info" ->
          {:ok, %{"ok" => true, "user" => %{"name" => "peng", "profile" => %{}}}}

        "/api/conversations.info" ->
          {:ok,
           %{
             "ok" => true,
             "channel" => %{
               "id" => params["channel"],
               "name" => "eng",
               "is_channel" => true,
               "is_private" => false
             }
           }}
      end
    end
  end

  defp workspace,
    do: %{"default_group_id" => "grp-1", "salix_tenant_id" => "ten-1"}

  defp source(toolkit, connection_id) do
    %{
      "appId" => toolkit,
      "appName" => String.capitalize(toolkit),
      "connectionId" => connection_id,
      "enabled" => true,
      "kind" => "composio",
      "toolkit" => toolkit
    }
  end
end
