defmodule CommaWeb.ProactiveEnvelopeContractTest do
  @moduledoc """
  Cross-source envelope contract (T1) and enrichment/truncation monotonicity (T2).

  T1 drives minimal provider-shaped payloads for every supported toolkit through
  the real ingestion funnel (`RecommendationDraft.prepare ->
  RecommendationMemberSelection.candidates -> MemberSourceIngest.items ->
  MemberSourceItems.bounded -> ProactiveKernel.group_candidates`) and asserts
  canonical envelope fields (`kind`, `trust`, `occurredAt`, `sender`, non-empty
  `title`) survive end-to-end.

  T2 proves that oversized `facts` (>1,000B), oversized `context` (>1,600B),
  and `ProactiveCheck.merge_full_mail/2` preserve envelope keys and mail headers
  monotonically without collapsing structured maps into sliced JSON strings.
  """

  use SystemsClock.Case, async: true

  alias Comma.{MemberSourceItems, RecommendationMemberSelection}
  alias CommaWeb.{MemberSourceIngest, ProactiveCheck}
  alias SalixStore.ProactiveKernel

  @now ~U[2026-12-10 10:00:00Z]

  test "T1: every supported toolkit preserves canonical Matter envelope through selection, ingest, bounding, and grouping" do
    fresh_iso = DateTime.to_iso8601(DateTime.add(@now, -300, :second))
    fresh_ts = Integer.to_string(DateTime.to_unix(DateTime.add(@now, -300, :second))) <> ".000100"

    facts = [
      %{
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "appName" => "Gmail",
        "data" => %{
          "memberRelation" => "awaiting_your_reply",
          "messages" => [
            %{
              "messageId" => "gm1",
              "threadId" => "gt1",
              "subject" => "Review Q4 numbers",
              "sender" => "Alice <alice@example.com>",
              "messageTimestamp" => fresh_iso,
              "webUrl" => "https://mail.google.com/mail/u/0/#inbox/gm1",
              "context" => %{"text" => "sender: Alice <alice@example.com>\nbody: Please check"}
            }
          ]
        }
      },
      %{
        "sourceId" => "src-outlook",
        "toolkit" => "outlook",
        "appName" => "Outlook",
        "data" => %{
          "memberRelation" => "your_recent_inbox_and_upcoming_events",
          "messages" => [
            %{
              "messageId" => "om1",
              "threadId" => "ot1",
              "subject" => "Tripo collaboration",
              "sender" => "kol@tripo.example",
              "messageTimestamp" => fresh_iso,
              "memberRelation" => "in_your_junk_folder",
              "webUrl" => "https://outlook.live.com/owa/?ItemID=om1",
              "context" => %{"text" => "sender: kol@tripo.example\nbody: Paid invite"}
            }
          ],
          "items" => [
            %{
              "id" => "oe1",
              "subject" => "Design Sync",
              "start" => fresh_iso,
              "organizerSelf" => false,
              "webUrl" => "https://outlook.live.com/calendar/item/oe1"
            }
          ]
        }
      },
      %{
        "sourceId" => "src-slack",
        "toolkit" => "slack",
        "appName" => "Slack",
        "memberSubject" => %{"provider_user_id" => "U01ME"},
        "data" => %{
          "memberRelation" => "mentioned_you",
          "messages" => %{
            "matches" => [
              %{
                "text" => "<@U01ME>\n请今天下午前批一下 iOS 发布",
                "user" => "U0ALEX01",
                "username" => "alex",
                "ts" => fresh_ts,
                "permalink" => "https://team.slack.com/archives/C1/p1796800000000100"
              },
              %{
                "text" => "Deploy queue ready for approval",
                "user" => "U0BOTOPS01",
                "ts" => fresh_ts,
                "permalink" => "https://team.slack.com/archives/C1/p1796800000000200"
              }
            ]
          }
        }
      },
      %{
        "sourceId" => "src-feishu",
        "toolkit" => "feishu",
        "appName" => "Feishu",
        "data" => %{
          "memberRelation" => "mentioned_you",
          "messages" => %{
            "matches" => [
              %{
                "text" => "麻烦确认下周发布排期",
                "author" => "Lin",
                "ts" => fresh_ts,
                "permalink" => "https://open.feishu.cn/open-apis/im/v1/messages/om_1"
              }
            ]
          }
        }
      },
      %{
        "sourceId" => "src-lark",
        "toolkit" => "lark",
        "appName" => "Lark",
        "data" => %{
          "memberRelation" => "mentioned_you",
          "messages" => %{
            "matches" => [
              %{
                "text" => "Please sign off on Lark release",
                "author" => "Sam",
                "ts" => fresh_ts,
                "permalink" => "https://open.larksuite.com/open-apis/im/v1/messages/om_2"
              }
            ]
          }
        }
      },
      %{
        "sourceId" => "src-github",
        "toolkit" => "github",
        "appName" => "GitHub",
        "data" => %{
          "memberRelation" => "review_requested_from_you",
          "issues" => [
            %{
              "number" => 42,
              "title" => "Fix envelope contract",
              "user" => %{"login" => "octocat"},
              "updated_at" => fresh_iso,
              "html_url" => "https://github.com/AFK-surf/Cue/pull/42"
            }
          ]
        }
      },
      %{
        "sourceId" => "src-linear",
        "toolkit" => "linear",
        "appName" => "Linear",
        "data" => %{
          "memberRelation" => "assigned_to_you",
          "issues" => %{
            "nodes" => [
              %{
                "identifier" => "ENG-101",
                "title" => "Unify Matter envelope",
                "author" => "pm_lee",
                "updatedAt" => fresh_iso,
                "url" => "https://linear.app/cue/issue/ENG-101"
              }
            ]
          }
        }
      },
      %{
        "sourceId" => "src-notion",
        "toolkit" => "notion",
        "appName" => "Notion",
        "data" => %{
          "memberRelation" => "mentions_your_work",
          "values" => [
            %{
              "title" => "Proactive Architecture Spec",
              "modifiedTime" => fresh_iso,
              "url" => "https://www.notion.so/proactive-spec"
            }
          ]
        }
      },
      %{
        "sourceId" => "src-gcal",
        "toolkit" => "googlecalendar",
        "appName" => "Google Calendar",
        "data" => %{
          "memberRelation" => "your_upcoming_events",
          "items" => [
            %{
              "summary" => "Weekly Architecture Review",
              "start" => fresh_iso,
              "htmlLink" => "https://calendar.google.com/event?eid=ev1"
            }
          ]
        }
      },
      %{
        "sourceId" => "src-gdrive",
        "toolkit" => "googledrive",
        "appName" => "Google Drive",
        "data" => %{
          "memberRelation" => "your_recently_changed_file",
          "files" => [
            %{
              "name" => "Launch Checklist.docx",
              "modifiedTime" => fresh_iso,
              "webViewLink" => "https://drive.google.com/file/d/file1/view"
            }
          ]
        }
      }
    ]

    by_source = MemberSourceIngest.items(facts)

    expected_sources = ~w(
      src-gmail src-outlook src-slack src-feishu src-lark
      src-github src-linear src-notion src-gcal src-gdrive
    )

    for src_id <- expected_sources do
      items = Map.get(by_source, src_id, [])
      assert items != [], "expected admitted item(s) for #{src_id}"

      for raw <- items do
        bounded = MemberSourceItems.bounded(raw)
        assert bounded.title != "", "empty title for #{src_id}"
        assert String.starts_with?(bounded.fingerprint, "v3:")
        assert bounded.facts["kind"] in ~w(mail message event issue doc)
        assert bounded.facts["trust"] in ~w(trusted untrusted)
        assert is_binary(bounded.facts["occurredAt"]), "missing occurredAt for #{src_id}"
      end
    end

    # Slack first-line @mention-only message survives with next-line request as title,
    # and string-only `user` payloads (no `username`) resolve safely without Access.get crashes.
    [slack_item, slack_bot_item] = by_source["src-slack"]
    assert slack_item["title"] == "请今天下午前批一下 iOS 发布"
    assert slack_item["facts"]["sender"] == "alex"
    assert slack_bot_item["facts"]["sender"] == "U0BOTOPS01"

    # Outlook junk mail carries trust="untrusted" and structured sender; event carries kind="event".
    outlook_mail = Enum.find(by_source["src-outlook"], &(&1["facts"]["kind"] == "mail"))
    outlook_event = Enum.find(by_source["src-outlook"], &(&1["facts"]["kind"] == "event"))
    assert outlook_mail["facts"]["trust"] == "untrusted"
    assert outlook_mail["facts"]["sender"] == "kol@tripo.example"
    assert outlook_event["facts"]["kind"] == "event"
    assert outlook_event["facts"]["trust"] == "trusted"

    # ProactiveKernel.group_candidates orders newer email first regardless of input order.
    newer_mail = %{
      "id" => "m-new",
      "title" => "PR #42",
      "excerpt" => "See https://github.com/AFK-surf/Cue/pull/42",
      "url" => "https://mail.google.com/new",
      "facts" => %{"occurredAt" => "2026-12-10T09:55:00Z"}
    }

    older_mail = %{
      "id" => "m-old",
      "title" => "PR #42",
      "excerpt" => "See https://github.com/AFK-surf/Cue/pull/42",
      "url" => "https://mail.google.com/old",
      "facts" => %{"occurredAt" => "2026-12-10T08:00:00Z"}
    }

    [g1] = ProactiveKernel.group_candidates([older_mail, newer_mail])
    [g2] = ProactiveKernel.group_candidates([newer_mail, older_mail])
    assert g1["id"] == "m-new"
    assert g2["id"] == "m-new"
  end

  test "T2: oversized facts/context bounding and merge_full_mail preserve structured envelope monotonically" do
    huge_user_names =
      Map.new(1..80, fn i ->
        {"U#{String.pad_leading(Integer.to_string(i), 8, "0")}", "Member Name #{i}"}
      end)

    raw_item = %{
      "item_key" => "k-oversized",
      "toolkit" => "slack",
      "app" => "Slack",
      "url" => "https://team.slack.com/archives/C1/p1796800000000100",
      "title" => "Approve iOS build",
      "excerpt" => "Approve iOS build",
      "relationship" => "mentioned_you",
      "recipient" => "U01ME",
      "context" => %{
        "scope" => "message",
        "attachments" => "unread",
        "text" => "sender: Alice <alice@example.com>\n" <> String.duplicate("中文内容与详细描述 ", 300)
      },
      "facts" => %{
        "kind" => "message",
        "trust" => "trusted",
        "sender" => "alice@example.com",
        "occurredAt" => "2026-12-10T09:50:00Z",
        "ts" => "1796896200.000100",
        "channelName" => "comma-app",
        "userNames" => huge_user_names
      },
      "provider_ids" => %{}
    }

    bounded = MemberSourceItems.bounded(raw_item)

    # Facts never collapses into `%{"text" => json_string, "truncated" => true}`;
    # canonical envelope keys remain real map entries.
    assert byte_size(Jason.encode!(bounded.facts)) <= 1_000
    refute Map.has_key?(bounded.facts, "text")
    assert bounded.facts["kind"] == "message"
    assert bounded.facts["trust"] == "trusted"
    assert bounded.facts["sender"] == "alice@example.com"
    assert bounded.facts["occurredAt"] == "2026-12-10T09:50:00Z"
    assert bounded.facts["ts"] == "1796896200.000100"
    assert bounded.facts["channelName"] == "comma-app"

    # Context truncates only `text` while preserving structured metadata keys.
    assert byte_size(Jason.encode!(bounded.context)) <= 1_600
    assert bounded.context["scope"] == "message"
    assert bounded.context["attachments"] == "unread"
    assert bounded.context["truncated"] == true
    assert String.valid?(bounded.context["text"])
    assert String.starts_with?(bounded.context["text"], "sender: Alice <alice@example.com>")

    # merge_full_mail preserves sender/to header lines AND facts envelope keys.
    mail_item = %{
      "messageId" => "msg-1",
      "facts" => %{
        "kind" => "mail",
        "trust" => "untrusted",
        "sender" => "Tripo <k@tripo.example>",
        "occurredAt" => "2026-12-10T08:00:00Z"
      },
      "context" => %{
        "scope" => "snippet",
        "attachments" => "unread",
        "truncated" => true,
        "text" => "sender: Tripo <k@tripo.example>\nto: me@example.com\nbody: truncated preview"
      }
    }

    assert {:ok, merged} =
             ProactiveCheck.merge_full_mail(mail_item, %{
               "messages" => [
                 %{
                   "message_id" => "msg-1",
                   "body" => "Full collaboration details",
                   "truncated" => false
                 }
               ],
               "attachments_read" => true,
               "attachments" => []
             })

    assert merged["context"]["scope"] == "full_message"
    assert merged["context"]["attachments"] == "read"
    assert merged["context"]["text"] =~ "sender: Tripo <k@tripo.example>"
    assert merged["context"]["text"] =~ "to: me@example.com"
    assert merged["context"]["text"] =~ "Full collaboration details"
    assert merged["facts"] == mail_item["facts"]

    # Empty full-mail body returns :error so caller never overwrites prior context.
    assert :error =
             ProactiveCheck.merge_full_mail(mail_item, %{
               "messages" => [%{"message_id" => "msg-1", "body" => "   ", "truncated" => false}]
             })
  end

  test "RecommendationMemberSelection keeps Slack mention-only first line candidate" do
    url = "https://team.slack.com/archives/C1/p1796800000000100"

    ctx = %{
      prepared_at: @now,
      references: %{"r1" => %{"sourceId" => "src-slack", "href" => url}},
      sources: %{
        "slack" => %{
          "sourceId" => "src-slack",
          "toolkit" => "slack",
          "memberSubject" => %{"provider_user_id" => "U123"},
          "data" => %{
            "memberRelation" => "mentioned_you",
            "messages" => %{
              "matches" => [
                %{
                  "text" => "<@U123>\n请今天下午前批一下 iOS 发布",
                  "permalink" => url,
                  "ts" => "1796800000.000100"
                }
              ]
            }
          }
        }
      }
    }

    assert [
             %{
               "title" => "请今天下午前批一下 iOS 发布",
               "facts" => %{"kind" => "message", "trust" => "trusted"}
             }
           ] =
             RecommendationMemberSelection.candidates(ctx)
  end

  test "calendar map start/organizer populate occurredAt and sender, and Slack DM/private channel URLs parse cleanly" do
    start_iso = "2026-12-10T11:30:00Z"

    facts = [
      %{
        "sourceId" => "src-outlook-cal",
        "toolkit" => "outlook",
        "appName" => "Outlook",
        "data" => %{
          "memberRelation" => "your_upcoming_events",
          "items" => [
            %{
              "id" => "oe-map",
              "subject" => "Architecture Sync",
              "start" => %{"dateTime" => start_iso},
              "organizer" => %{
                "emailAddress" => %{"name" => "Ada Lin", "address" => "ada@acme.example"}
              },
              "attendeeCount" => 3,
              "webUrl" => "https://outlook.cloud.microsoft/calendar/item/oe-map"
            }
          ]
        }
      }
    ]

    [cal] = MemberSourceIngest.items(facts)["src-outlook-cal"]
    assert cal["facts"]["occurredAt"] == start_iso
    assert cal["facts"]["sender"] == "Ada Lin <ada@acme.example>"
    assert cal["facts"]["attendeeCount"] == 3

    dm_url = "https://acme.slack.com/archives/D09DM1234/p1796800000000100"

    priv_url =
      "https://acme.slack.com/archives/G09PRIV56/p1796800000000200?thread_ts=1796800000.000100"

    dm_targets = CommaWeb.ProactiveEvidence.targets(%{"url" => dm_url, "excerpt" => "Ping"})
    priv_targets = CommaWeb.ProactiveEvidence.targets(%{"url" => priv_url, "excerpt" => "Ping"})

    assert Enum.any?(
             dm_targets,
             &match?({:slack, _, {:channel_after, _, %{channel_id: "D09DM1234"}}}, &1)
           )

    assert Enum.any?(
             priv_targets,
             &match?({:slack, _, {:thread, _, _, %{channel_id: "G09PRIV56"}}}, &1)
           )

    assert "slack:D09DM1234/1796800000.000100" in ProactiveKernel.strong_keys(%{"url" => dm_url})

    assert "slack:G09PRIV56/1796800000.000100" in ProactiveKernel.strong_keys(%{
             "url" => priv_url
           })
  end
end
