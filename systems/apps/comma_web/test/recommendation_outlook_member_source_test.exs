defmodule CommaWeb.RecommendationOutlookMemberSourceTest do
  use SystemsClock.Case, async: true
  alias CommaWeb.RecommendationOutlookMemberSource, as: Source

  defp read(mail, events, answers \\ []) do
    profile =
      Keyword.get(answers, :profile, {:ok, %{"id" => "user-1", "mail" => "me@example.com"}})

    request = fn "GET", url, opts ->
      uri = URI.parse(url)
      query = URI.decode_query(uri.query || "")

      case uri.path do
        "/v1.0/me" ->
          profile

        "/v1.0/me/mailFolders/inbox/messages" ->
          # Text bodies, so the message's own text replaces the short preview.
          assert query["$select"] =~ "uniqueBody"

          assert [%{"name" => "Prefer", "value" => ~s(outlook.body-content-type="text")}] =
                   opts[:parameters]

          assert query["$top"] == "40"
          assert query["$filter"] =~ "receivedDateTime ge"
          assert query["$orderby"] == "receivedDateTime desc"
          refute query["$filter"] =~ "importance"
          mail

        "/v1.0/me/calendarView" ->
          assert query["$top"] == "40"
          events

        "/v1.0/me/mailFolders/junkemail/messages" ->
          assert query["$filter"] =~ "receivedDateTime ge"
          Keyword.get(answers, :junk, {:ok, %{"value" => []}})

        "/v1.0/me/messages" ->
          assert query["$top"] == "50"
          assert query["$filter"] =~ "isRead eq false"
          assert query["$filter"] =~ "isDraft eq false"
          assert query["$orderby"] == "receivedDateTime desc"
          Keyword.get(answers, :unread_all, {:ok, %{"value" => []}})

        "/v1.0/me/mailFolders/SentItems/messages" ->
          assert query["$top"] == "50"
          assert query["$filter"] == "sentDateTime ge 2026-09-03T12:00:00Z"
          assert query["$orderby"] == "sentDateTime desc"
          Keyword.get(answers, :sent, {:ok, %{"value" => []}})

        "/v1.0/me/mailFolders/inbox" ->
          if on_folder = answers[:on_folder], do: on_folder.("inbox")

          Keyword.get(
            answers,
            :inbox_folder,
            {:ok, %{"id" => "inbox-id", "parentFolderId" => "root-id"}}
          )

        "/v1.0/me/mailFolders/" <> encoded_fid ->
          fid = URI.decode_www_form(encoded_fid)
          if on_folder = answers[:on_folder], do: on_folder.(fid)
          folders = Keyword.get(answers, :folders, %{})
          Map.get(folders, fid, {:error, {:member_provider_http, 404}})
      end
    end

    Source.read(request, ~U[2026-10-03 12:00:00Z])
  end

  test "bounded mail and calendar, deduplicated by conversation/event and tied to self" do
    mail = fn id, thread ->
      %{
        "id" => id,
        "conversationId" => thread,
        "webLink" => "https://outlook.office.com/mail/#{id}",
        "subject" => "Review",
        "receivedDateTime" => "2026-10-03T11:00:00Z",
        "from" => %{"emailAddress" => %{"address" => "person@example.com"}},
        "bodyPreview" => "Please review"
      }
    end

    event = fn id, address ->
      %{
        "id" => id,
        "webLink" => "https://outlook.office.com/calendar/#{id}",
        "subject" => "Discuss",
        "organizer" => %{"emailAddress" => %{"address" => address}}
      }
    end

    assert {:ok, data, %{"provider_user_id" => "user-1"}} =
             read(
               {:ok, %{"value" => [mail.("m1", "t1"), mail.("m2", "t1"), mail.("m3", "t2")]}},
               {:ok,
                %{
                  "value" => [
                    event.("e1", "me@example.com"),
                    event.("e1", "me@example.com"),
                    event.("e2", "other@example.com")
                  ]
                }}
             )

    assert Enum.map(data["messages"], & &1["messageId"]) == ~w(m1 m3)
    assert length(data["items"]) == 1
    assert hd(data["messages"])["context"]["text"] =~ "sender: person@example.com"
    assert hd(data["messages"])["context"]["text"] =~ "Please review"
    refute Map.has_key?(data, :source_warnings)
  end

  test "collected Outlook mail and events become member candidates" do
    assert {:ok, data, subject} =
             read(
               {:ok,
                %{
                  "value" => [
                    %{
                      "id" => "m1",
                      "conversationId" => "t1",
                      "webLink" => "https://outlook.office.com/mail/m1",
                      "subject" => "Review the contract",
                      "receivedDateTime" => "2026-10-03T11:00:00Z"
                    }
                  ]
                }},
               {:ok,
                %{
                  "value" => [
                    %{
                      "id" => "e1",
                      "webLink" => "https://outlook.office.com/calendar/e1",
                      "subject" => "Contract sync",
                      "organizer" => %{"emailAddress" => %{"address" => "me@example.com"}}
                    }
                  ]
                }}
             )

    fact = %{
      "sourceId" => "ca_outlook",
      "toolkit" => "outlook",
      "appName" => "Outlook",
      "memberSubject" => subject,
      "data" => data
    }

    context =
      Comma.RecommendationDraft.prepare(
        [fact],
        Comma.Recommendations.source_evidence([fact]),
        "member"
      )

    assert context
           |> Comma.RecommendationMemberSelection.candidates()
           |> Enum.map(&{&1["title"], &1["url"]})
           |> Enum.sort() == [
             {"Contract sync", "https://outlook.office.com/calendar/e1"},
             {"Review the contract", "https://outlook.office.com/mail/m1"}
           ]

    # The mail Task and Routine paths find the message identity by its URL.
    assert [%{"threadId" => "t1", "messageId" => "m1"}] = data["messages"]
  end

  test "a message's own text reaches the judgment beyond the preview" do
    mail = %{
      "id" => "m1",
      "conversationId" => "t1",
      "webLink" => "https://outlook.office.com/mail/m1",
      "subject" => "Final reminder: Your account will be deleted soon",
      "receivedDateTime" => "2026-10-03T11:00:00Z",
      "bodyPreview" => "Your account is scheduled for deletion in a few days",
      "uniqueBody" => %{
        "contentType" => "text",
        "content" =>
          "Your account is scheduled for deletion in a few days\r\n\r\n" <>
            "Sign in within the next 3 days, or your account and vault are permanently deleted."
      }
    }

    assert {:ok, %{"messages" => [message]}, _} =
             read({:ok, %{"value" => [mail]}}, {:ok, %{"value" => []}})

    assert message["context"]["text"] =~
             "Sign in within the next 3 days, or your account and vault are permanently deleted."
  end

  test "recent junk mail joins the inbox mail, marked as junk" do
    mail = fn id, minute ->
      %{
        "id" => id,
        "conversationId" => "t-" <> id,
        "webLink" => "https://outlook.office.com/mail/#{id}",
        "subject" => id,
        "receivedDateTime" => "2026-10-03T11:#{String.pad_leading("#{minute}", 2, "0")}:00Z",
        "from" => %{"emailAddress" => %{"address" => "someone@example.com"}},
        "bodyPreview" => "Text of " <> id
      }
    end

    junk = for n <- 1..12, do: mail.("junk#{n}", n)
    # The same conversation in the inbox stays inbox mail.
    moved = Map.put(mail.("moved", 30), "conversationId", "t-inbox")

    assert {:ok, %{"messages" => messages}, _} =
             read(
               {:ok, %{"value" => [mail.("inbox", 0)]}},
               {:ok, %{"value" => []}},
               junk: {:ok, %{"value" => [moved | junk]}}
             )

    assert [%{"messageId" => "inbox"} = inbox | junk] = messages
    refute inbox["memberRelation"]
    assert Enum.map(junk, & &1["messageId"]) == for(n <- 12..3//-1, do: "junk#{n}")
    assert Enum.all?(junk, &(&1["memberRelation"] == "in_your_junk_folder"))
  end

  test "a failed junk read leaves the inbox mail without a warning" do
    assert {:ok, %{"messages" => [%{"messageId" => "m1"}]} = data, _} =
             read(
               {:ok,
                %{
                  "value" => [
                    %{
                      "id" => "m1",
                      "conversationId" => "t1",
                      "webLink" => "https://outlook.office.com/mail/m1",
                      "receivedDateTime" => "2026-10-03T11:00:00Z",
                      "bodyPreview" => "Hello"
                    }
                  ]
                }},
               {:ok, %{"value" => []}},
               junk: {:error, {:member_provider_http, 403}}
             )

    refute Map.has_key?(data, :source_warnings)
  end

  test "one unreadable relationship is warned; neither readable is not empty success" do
    assert {:ok, data, _} = read({:error, {:member_provider_http, 403}}, {:ok, %{"value" => []}})
    assert data[:source_warnings] == [{:member_provider_http, 403}]

    assert {:error, :member_source_context_unavailable} =
             read({:error, :denied}, {:error, :denied})
  end

  test "identity is required and unrelated URL cannot enter facts" do
    item = %{
      "id" => "m1",
      "conversationId" => "c1",
      "webLink" => "https://outlook.evil.example/mail",
      "receivedDateTime" => "2026-10-03T11:00:00Z"
    }

    assert {:ok, %{"messages" => []}, _} =
             read({:ok, %{"value" => [item]}}, {:ok, %{"value" => []}})

    assert {:error, :invalid_provider_response} =
             read(
               {:ok, %{"value" => []}},
               {:ok, %{"value" => []}},
               profile: {:ok, %{"mail" => "me@example.com"}}
             )
  end

  test "own_sent_messages reads 30-day SentItems deduplicated by conversation and validates URLs" do
    request = fn "GET", url, _opts ->
      uri = URI.parse(url)
      query = URI.decode_query(uri.query || "")

      case uri.path do
        "/v1.0/me" ->
          {:ok, %{"id" => "user-1", "mail" => "me@example.com"}}

        "/v1.0/me/mailFolders/SentItems/messages" ->
          assert query["$top"] == "25"
          assert query["$filter"] == "sentDateTime ge 2026-09-03T12:00:00Z"
          assert query["$orderby"] == "sentDateTime desc"

          {:ok,
           %{
             "value" => [
               %{
                 "id" => "s1",
                 "conversationId" => "c1",
                 "subject" => "Re: SOC2 audit evidence",
                 "sentDateTime" => "2026-10-02T10:00:00Z",
                 "bodyPreview" => "Older reply",
                 "webLink" => "https://outlook.office.com/mail/s1",
                 "toRecipients" => [
                   %{"emailAddress" => %{"name" => "Auditor", "address" => "audit@firm.example"}}
                 ]
               },
               %{
                 "id" => "s2",
                 "conversationId" => "c1",
                 "subject" => "Re: SOC2 audit evidence",
                 "sentDateTime" => "2026-10-03T09:00:00Z",
                 "bodyPreview" => "Uploaded final access review logs.",
                 "webLink" => "https://outlook.office.com/mail/s2",
                 "toRecipients" => [
                   %{"emailAddress" => %{"name" => "Auditor", "address" => "audit@firm.example"}}
                 ]
               },
               %{
                 "id" => "bad",
                 "conversationId" => "c2",
                 "subject" => "Spoofed host",
                 "sentDateTime" => "2026-10-03T11:00:00Z",
                 "bodyPreview" => "Should be dropped",
                 "webLink" => "https://outlook.evil.example/mail/bad"
               }
             ]
           }}
      end
    end

    assert {:ok, [item], %{"provider_user_id" => "user-1"}} =
             Source.own_sent_messages(request, ~U[2026-10-03 12:00:00Z])

    assert item["app"] == "Outlook"
    assert item["subject"] == "Re: SOC2 audit evidence"
    assert item["to"] == "Auditor <audit@firm.example>"
    assert item["snippet"] == "Uploaded final access review logs."
    assert item["url"] == "https://outlook.office.com/mail/s2"
  end

  test "calendarView requests chronological $orderby and admits outlook.cloud.microsoft links" do
    request = fn "GET", url, _opts ->
      uri = URI.parse(url)
      query = URI.decode_query(uri.query || "")

      case uri.path do
        "/v1.0/me" ->
          {:ok, %{"id" => "user-1", "mail" => "me@example.com"}}

        "/v1.0/me/calendarView" ->
          assert query["$orderby"] == "start/dateTime"

          {:ok,
           %{
             "value" => [
               %{
                 "id" => "ev-1",
                 "subject" => "Launch Prep",
                 "start" => %{"dateTime" => "2026-10-03T13:00:00", "timeZone" => "UTC"},
                 "end" => %{"dateTime" => "2026-10-03T13:30:00", "timeZone" => "UTC"},
                 "webLink" => "https://outlook.cloud.microsoft/calendar/item/ev-1",
                 "isAllDay" => false,
                 "organizer" => %{
                   "emailAddress" => %{"name" => "Me", "address" => "me@example.com"}
                 },
                 "attendees" => [
                   %{"emailAddress" => %{"name" => "Ada", "address" => "ada@example.com"}}
                 ]
               }
             ]
           }}

        _ ->
          {:ok, %{"value" => []}}
      end
    end

    assert {:ok, %{"items" => [event]}, _} = Source.read(request, ~U[2026-10-03 12:00:00Z])
    assert event["id"] == "ev-1"
    assert event["webUrl"] == "https://outlook.cloud.microsoft/calendar/item/ev-1"
  end

  test "reads unread Inbox-subtree mail and sent-thread replies via ancestor walk, excluding hidden, system, read, draft, and answered mail" do
    msg = fn id, conv, folder, at, opts ->
      %{
        "id" => id,
        "conversationId" => conv,
        "parentFolderId" => folder,
        "webLink" => "https://outlook.office.com/mail/#{id}",
        "subject" => Keyword.get(opts, :subject, id),
        "receivedDateTime" => at,
        "isRead" => Keyword.get(opts, :is_read, false),
        "isDraft" => Keyword.get(opts, :is_draft, false),
        "from" => %{
          "emailAddress" => %{"address" => Keyword.get(opts, :from, "person@example.com")}
        },
        "bodyPreview" => "Body of #{id}"
      }
    end

    inbox_old = msg.("in-1", "conv-thread", "inbox-id", "2026-10-03T09:00:00Z", is_read: true)
    news_reply = msg.("news-reply", "conv-thread", "news-id", "2026-10-03T11:00:00Z", [])
    news_older = msg.("news-older", "conv-thread", "news-id", "2026-10-03T08:00:00Z", [])
    news_other = msg.("news-other", "conv-other", "nested-id", "2026-10-03T10:30:00Z", [])
    news_answered = msg.("news-ans", "conv-ans", "news-id", "2026-10-03T09:30:00Z", [])
    news_read = msg.("news-read", "conv-read", "news-id", "2026-10-03T11:10:00Z", is_read: true)

    news_draft =
      msg.("news-draft", "conv-draft", "news-id", "2026-10-03T11:10:00Z", is_draft: true)

    news_self =
      msg.("news-self", "conv-self", "news-id", "2026-10-03T11:10:00Z", from: "ME@example.com")

    hidden_msg = msg.("hid", "conv-hid", "hidden-sub", "2026-10-03T11:15:00Z", [])
    archive_msg = msg.("arch", "conv-arch", "archive-id", "2026-10-03T11:15:00Z", [])
    deleted_sub_msg = msg.("del", "conv-del", "deleted-sub", "2026-10-03T11:15:00Z", [])
    snoozed_msg = msg.("snz", "conv-snz", "snoozed-id", "2026-10-03T11:15:00Z", [])
    rss_msg = msg.("rss", "conv-rss", "rss-id", "2026-10-03T11:15:00Z", [])
    gone_msg = msg.("gone", "conv-gone", "deleted-mid-poll", "2026-10-03T11:15:00Z", [])
    junk_same = msg.("junk-dup", "conv-other", "junk-id", "2026-10-03T10:00:00Z", [])
    junk_only = msg.("junk-1", "conv-junk", "junk-id", "2026-10-03T10:00:00Z", [])

    folders = %{
      "news-id" =>
        {:ok, %{"id" => "news-id", "parentFolderId" => "inbox-id", "isHidden" => false}},
      "work-id" =>
        {:ok, %{"id" => "work-id", "parentFolderId" => "inbox-id", "isHidden" => false}},
      "nested-id" =>
        {:ok, %{"id" => "nested-id", "parentFolderId" => "work-id", "isHidden" => false}},
      "hidden-sub" =>
        {:ok, %{"id" => "hidden-sub", "parentFolderId" => "inbox-id", "isHidden" => true}},
      "archive-id" =>
        {:ok, %{"id" => "archive-id", "parentFolderId" => "root-id", "isHidden" => false}},
      "deleted-id" =>
        {:ok, %{"id" => "deleted-id", "parentFolderId" => "root-id", "isHidden" => false}},
      "deleted-sub" =>
        {:ok, %{"id" => "deleted-sub", "parentFolderId" => "deleted-id", "isHidden" => false}},
      "snoozed-id" =>
        {:ok, %{"id" => "snoozed-id", "parentFolderId" => "root-id", "isHidden" => false}},
      "rss-id" => {:ok, %{"id" => "rss-id", "parentFolderId" => "root-id", "isHidden" => false}}
    }

    sent = [
      %{
        "id" => "s1",
        "conversationId" => "conv-thread",
        "sentDateTime" => "2026-10-03T10:00:00Z",
        "parentFolderId" => "sent-id"
      },
      %{
        "id" => "s2",
        "conversationId" => "conv-ans",
        "sentDateTime" => "2026-10-03T09:30:00Z",
        "parentFolderId" => "sent-id"
      }
    ]

    assert {:ok, data, _} =
             read(
               {:ok, %{"value" => [inbox_old]}},
               {:ok, %{"value" => []}},
               junk: {:ok, %{"value" => [junk_same, junk_only]}},
               unread_all:
                 {:ok,
                  %{
                    "value" => [
                      inbox_old,
                      news_reply,
                      news_older,
                      news_other,
                      news_answered,
                      news_read,
                      news_draft,
                      news_self,
                      hidden_msg,
                      archive_msg,
                      deleted_sub_msg,
                      snoozed_msg,
                      rss_msg,
                      gone_msg
                    ]
                  }},
               sent: {:ok, %{"value" => sent}},
               folders: folders
             )

    # `in-1` (09:00) is positively answered by `s1` (10:00) so it is pruned;
    # `junk-dup` stays in raw `read/2` output and is only deduplicated post-pack
    # inside `RecommendationSourceCollector.member_fact/4` once `news-other` fits.
    assert Enum.map(data["messages"], &{&1["messageId"], &1["memberRelation"], &1["memberLane"]}) ==
             [
               {"news-reply", "replied_in_your_thread", "outlook_sent_replies"},
               {"news-other", "in_your_mail_folder", "outlook_folders"},
               {"junk-dup", "in_your_junk_folder", nil},
               {"junk-1", "in_your_junk_folder", nil}
             ]

    assert Enum.sort(data[:source_lanes]) == ~w(outlook_folders outlook_sent_replies)
    refute Map.has_key?(data, :source_warnings)

    # Full A -> B -> C -> D closure: once the member sends D (12:00), both A and C exit.
    sent_with_d =
      sent ++
        [
          %{
            "id" => "s-d",
            "conversationId" => "conv-thread",
            "sentDateTime" => "2026-10-03T12:00:00Z",
            "parentFolderId" => "sent-id"
          }
        ]

    assert {:ok, closed_data, _} =
             read(
               {:ok, %{"value" => [inbox_old]}},
               {:ok, %{"value" => []}},
               unread_all: {:ok, %{"value" => [news_reply]}},
               sent: {:ok, %{"value" => sent_with_d}},
               folders: folders
             )

    assert closed_data["messages"] == []
    assert is_map(closed_data[:source_answered_threads])
    assert Map.has_key?(closed_data[:source_answered_threads], "conv-thread")

    # Even when an unrelated folder GET returns 503 (closing extra_lanes), valid
    # SentItems still prune answered Inbox mail and emit :source_answered_threads.
    news_unrelated = %{
      news_reply
      | "id" => "news-unrel",
        "conversationId" => "conv-unrel",
        "webLink" => "https://outlook.office.com/mail/news-unrel"
    }

    assert {:ok, degraded_data, _} =
             read(
               {:ok, %{"value" => [inbox_old]}},
               {:ok, %{"value" => []}},
               unread_all: {:ok, %{"value" => [news_reply, news_unrelated]}},
               sent: {:ok, %{"value" => sent_with_d}},
               folders: Map.put(folders, "news-id", {:error, {:member_provider_http, 503}})
             )

    assert degraded_data["messages"] == []
    refute Map.has_key?(degraded_data, :source_lanes)
    assert Map.has_key?(degraded_data[:source_answered_threads], "conv-thread")

    # Fractional-second UTC sort: 10:00:00.500Z beats 10:00:00Z (not ASCII 'Z' > '.'),
    # so a 10:00:00.200Z SentItems message does not drop the newer .500Z Inbox mail.
    # Blank-subject fallback applies only to expanded subfolder items (guarded by
    # lane_baselines), leaving Inbox raw subjects unchanged so old blank Inbox mail
    # does not wake on deploy.
    frac_old = %{
      inbox_old
      | "id" => "f-old",
        "conversationId" => "conv-frac",
        "webLink" => "https://outlook.office.com/mail/f-old",
        "receivedDateTime" => "2026-10-03T10:00:00Z",
        "subject" => "Old"
    }

    frac_new = %{
      inbox_old
      | "id" => "f-new",
        "conversationId" => "conv-frac",
        "webLink" => "https://outlook.office.com/mail/f-new",
        "receivedDateTime" => "2026-10-03T10:00:00.500Z",
        "subject" => "   ",
        "bodyPreview" => "Follow-up after your reply"
    }

    blank_sub = %{
      news_reply
      | "id" => "sub-blank",
        "conversationId" => "conv-blank-sub",
        "webLink" => "https://outlook.office.com/mail/sub-blank",
        "subject" => "   ",
        "bodyPreview" => "Subfolder reply preview"
    }

    sent_mid = [
      %{
        "id" => "s-mid",
        "conversationId" => "conv-frac",
        "sentDateTime" => "2026-10-03T10:00:00.200Z",
        "parentFolderId" => "sent-id"
      }
    ]

    assert {:ok, frac_data, _} =
             read(
               {:ok, %{"value" => [frac_old, frac_new]}},
               {:ok, %{"value" => []}},
               unread_all: {:ok, %{"value" => [blank_sub]}},
               sent: {:ok, %{"value" => sent_mid}},
               folders: folders
             )

    assert [
             %{"messageId" => "f-new", "subject" => "   "},
             %{"messageId" => "sub-blank", "subject" => "Subfolder reply preview"}
           ] = frac_data["messages"]
  end

  test "Outlook subfolder expansion fails closed on SentItems pagination, transient folder errors, or extra-read errors" do
    unread = fn id, conv, folder, at ->
      %{
        "id" => id,
        "conversationId" => conv,
        "parentFolderId" => folder,
        "webLink" => "https://outlook.office.com/mail/#{id}",
        "subject" => id,
        "receivedDateTime" => at,
        "isRead" => false,
        "isDraft" => false,
        "from" => %{"emailAddress" => %{"address" => "person@example.com"}},
        "bodyPreview" => "Hi"
      }
    end

    news_folder = %{
      "news-id" =>
        {:ok, %{"id" => "news-id", "parentFolderId" => "inbox-id", "isHidden" => false}}
    }

    # Paginated SentItems drops candidates at or before (<=) the oldest returned sent time.
    assert {:ok, data, _} =
             read(
               {:ok, %{"value" => []}},
               {:ok, %{"value" => []}},
               unread_all:
                 {:ok,
                  %{
                    "value" => [
                      unread.("recent", "c-rec", "news-id", "2026-10-03T10:30:00Z"),
                      unread.("tie", "c-tie", "news-id", "2026-10-03T10:00:00Z"),
                      unread.("older", "c-old", "news-id", "2026-10-02T09:00:00Z")
                    ]
                  }},
               sent:
                 {:ok,
                  %{
                    "value" => [
                      %{
                        "id" => "s1",
                        "conversationId" => "c-rec",
                        "sentDateTime" => "2026-10-03T10:00:00Z"
                      }
                    ],
                    "@odata.nextLink" => "https://graph.microsoft.com/v1.0/me/next"
                  }},
               folders: news_folder
             )

    assert Enum.map(data["messages"], & &1["messageId"]) == ["recent"]

    # Mixed valid + malformed SentItems page fails closed instead of skipping corrupt rows.
    assert {:ok, data, _} =
             read(
               {:ok, %{"value" => []}},
               {:ok, %{"value" => []}},
               unread_all:
                 {:ok, %{"value" => [unread.("m1", "c1", "news-id", "2026-10-03T11:00:00Z")]}},
               sent:
                 {:ok,
                  %{
                    "value" => [
                      %{
                        "id" => "s-bad",
                        "conversationId" => "c1",
                        "sentDateTime" => "not-a-timestamp"
                      },
                      %{
                        "id" => "s-ok",
                        "conversationId" => "c-other",
                        "sentDateTime" => "2026-10-03T09:00:00Z"
                      }
                    ]
                  }},
               folders: news_folder
             )

    assert data["messages"] == []
    refute Map.has_key?(data, :source_lanes)

    # Empty SentItems page with nextLink fails closed and omits :source_lanes.
    assert {:ok, data, _} =
             read(
               {:ok, %{"value" => []}},
               {:ok, %{"value" => []}},
               unread_all:
                 {:ok, %{"value" => [unread.("m1", "c1", "news-id", "2026-10-03T11:00:00Z")]}},
               sent:
                 {:ok, %{"value" => [], "@odata.nextLink" => "https://graph.microsoft.com/next"}},
               folders: news_folder
             )

    assert data["messages"] == []
    refute Map.has_key?(data, :source_lanes)

    # Transient 503 on folder metadata lookup aborts the entire extra lane without warning.
    assert {:ok, data, _} =
             read(
               {:ok, %{"value" => []}},
               {:ok, %{"value" => []}},
               unread_all:
                 {:ok,
                  %{
                    "value" => [
                      unread.("ok", "c1", "news-id", "2026-10-03T11:00:00Z"),
                      unread.("err", "c2", "flaky-id", "2026-10-03T11:00:00Z")
                    ]
                  }},
               folders: Map.put(news_folder, "flaky-id", {:error, {:member_provider_http, 503}})
             )

    assert data["messages"] == []
    refute Map.has_key?(data, :source_lanes)
    refute Map.has_key?(data, :source_warnings)

    # When all unread messages are already in inferred inbox/junk/sent folders, zero folder GETs run.
    test_pid = self()

    assert {:ok, data, _} =
             read(
               {:ok, %{"value" => [unread.("in-1", "c-in", "inbox-id", "2026-10-03T11:00:00Z")]}},
               {:ok, %{"value" => []}},
               unread_all:
                 {:ok,
                  %{"value" => [unread.("in-2", "c-in", "inbox-id", "2026-10-03T11:05:00Z")]}},
               on_folder: &send(test_pid, {:folder_lookup, &1})
             )

    refute_received {:folder_lookup, _}
    assert Enum.sort(data[:source_lanes]) == ~w(outlook_folders outlook_sent_replies)
  end

  test "Outlook ancestor walk enforces exact 8-edge depth on multi-start chains, rejects cycles, and bounds lookups to 60" do
    unread = fn id, folder ->
      %{
        "id" => id,
        "conversationId" => "c-#{id}",
        "parentFolderId" => folder,
        "webLink" => "https://outlook.office.com/mail/#{id}",
        "subject" => id,
        "receivedDateTime" => "2026-10-03T11:00:00Z",
        "isRead" => false,
        "isDraft" => false,
        "from" => %{"emailAddress" => %{"address" => "person@example.com"}},
        "bodyPreview" => "Hi"
      }
    end

    chain = fn n ->
      Map.new(1..n, fn i ->
        parent = if i == 1, do: "inbox-id", else: "f#{i - 1}"
        {"f#{i}", {:ok, %{"id" => "f#{i}", "parentFolderId" => parent, "isHidden" => false}}}
      end)
    end

    # Depth 8 allowed (single-start and multi-start).
    assert {:ok, d8, _} =
             read(
               {:ok, %{"value" => []}},
               {:ok, %{"value" => []}},
               unread_all: {:ok, %{"value" => for(i <- 1..8, do: unread.("m#{i}", "f#{i}"))}},
               folders: chain.(8)
             )

    assert length(d8["messages"]) == 8
    assert Enum.sort(d8[:source_lanes]) == ~w(outlook_folders outlook_sent_replies)

    # Depth 9 fails closed even when every intermediate folder starts in wave 0.
    assert {:ok, d9, _} =
             read(
               {:ok, %{"value" => []}},
               {:ok, %{"value" => []}},
               unread_all: {:ok, %{"value" => for(i <- 1..9, do: unread.("m#{i}", "f#{i}"))}},
               folders: chain.(9)
             )

    assert d9["messages"] == []
    refute Map.has_key?(d9, :source_lanes)

    # Cycle is excluded cleanly (not allowed, not infinite).
    cycle = %{
      "cy1" => {:ok, %{"id" => "cy1", "parentFolderId" => "cy2", "isHidden" => false}},
      "cy2" => {:ok, %{"id" => "cy2", "parentFolderId" => "cy1", "isHidden" => false}}
    }

    assert {:ok, cy, _} =
             read(
               {:ok, %{"value" => []}},
               {:ok, %{"value" => []}},
               unread_all: {:ok, %{"value" => [unread.("mc", "cy1")]}},
               folders: cycle
             )

    assert cy["messages"] == []

    # Lookup budget: 30 distinct folders each 2 hops (60 lookups) succeeds; 31 (62) fails closed.
    two_hop = fn count ->
      Enum.reduce(1..count, {%{}, []}, fn i, {fmap, msgs} ->
        fmap =
          fmap
          |> Map.put(
            "leaf#{i}",
            {:ok, %{"id" => "leaf#{i}", "parentFolderId" => "mid#{i}", "isHidden" => false}}
          )
          |> Map.put(
            "mid#{i}",
            {:ok, %{"id" => "mid#{i}", "parentFolderId" => "inbox-id", "isHidden" => false}}
          )

        {fmap, [unread.("b#{i}", "leaf#{i}") | msgs]}
      end)
    end

    {f60, m60} = two_hop.(30)

    assert {:ok, ok60, _} =
             read({:ok, %{"value" => []}}, {:ok, %{"value" => []}},
               unread_all: {:ok, %{"value" => m60}},
               folders: f60
             )

    assert length(ok60["messages"]) == 15

    {f62, m62} = two_hop.(31)

    assert {:ok, bad62, _} =
             read({:ok, %{"value" => []}}, {:ok, %{"value" => []}},
               unread_all: {:ok, %{"value" => m62}},
               folders: f62
             )

    assert bad62["messages"] == []
    refute Map.has_key?(bad62, :source_lanes)

    # Chunked 429 on chunk 1 stops firing chunk 2 (7th+ folder).
    test_pid = self()

    folders_429 =
      Map.new(1..10, fn i ->
        resp =
          if i == 1,
            do: {:error, {:member_provider_http, 429}},
            else: {:ok, %{"id" => "r#{i}", "parentFolderId" => "inbox-id", "isHidden" => false}}

        {"r#{i}", resp}
      end)

    assert {:ok, r429, _} =
             read({:ok, %{"value" => []}}, {:ok, %{"value" => []}},
               unread_all: {:ok, %{"value" => for(i <- 1..10, do: unread.("u#{i}", "r#{i}"))}},
               folders: folders_429,
               on_folder: fn
                 "inbox" -> :ok
                 fid -> send(test_pid, {:chunk_fid, fid})
               end
             )

    assert r429["messages"] == []
    refute Map.has_key?(r429, :source_lanes)
    refute_received {:chunk_fid, "r7"}
  end

  test "Calendar selects isAllDay and preserves it only for all-day events" do
    test_pid = self()

    request = fn "GET", url, _opts ->
      uri = URI.parse(url)
      query = URI.decode_query(uri.query || "")

      case uri.path do
        "/v1.0/me" ->
          {:ok, %{"id" => "user-1", "mail" => "me@example.com"}}

        "/v1.0/me/calendarView" ->
          send(test_pid, {:calendar_select, query["$select"]})

          {:ok,
           %{
             "value" => [
               %{
                 "id" => "allday-1",
                 "subject" => "My Birthday",
                 "isAllDay" => true,
                 "start" => %{"dateTime" => "2026-12-28T00:00:00.0000000", "timeZone" => "UTC"},
                 "end" => %{"dateTime" => "2026-12-29T00:00:00.0000000", "timeZone" => "UTC"},
                 "webLink" => "https://outlook.office.com/calendar/allday-1",
                 "organizer" => %{"emailAddress" => %{"address" => "me@example.com"}}
               },
               %{
                 "id" => "timed-1",
                 "subject" => "Design review",
                 "isAllDay" => false,
                 "start" => %{"dateTime" => "2026-12-28T10:00:00.0000000", "timeZone" => "UTC"},
                 "end" => %{"dateTime" => "2026-12-28T10:30:00.0000000", "timeZone" => "UTC"},
                 "webLink" => "https://outlook.office.com/calendar/timed-1",
                 "organizer" => %{"emailAddress" => %{"address" => "me@example.com"}}
               }
             ]
           }}

        _ ->
          {:ok, %{"value" => []}}
      end
    end

    assert {:ok, %{"items" => items}, _} = Source.read(request, ~U[2026-12-28 08:00:00Z])
    assert_received {:calendar_select, select}
    assert select =~ "isAllDay"

    by_id = Map.new(items, &{&1["id"], &1})
    assert by_id["allday-1"]["isAllDay"] == true
    refute Map.has_key?(by_id["timed-1"], "isAllDay")
  end
end
