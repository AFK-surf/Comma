defmodule CommaWeb.ProactiveNoiseReductionTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  import Comma.WorkspaceTestSupport
  import Ecto.Query, only: [from: 2]

  alias Comma.{
    Accounts,
    Data.MemberSourceItem,
    Data.MemberSourceState,
    Recommendations,
    Repo
  }

  alias CommaWeb.{
    HomeMail,
    MemberPortrait,
    ProactiveCheck,
    ProactiveDirectHome,
    ProactiveOwnerContext
  }

  alias CommaWeb.ProactiveCheck.{Delivery, Pipeline, Screening}
  alias SalixIM.{Conversations, ConversationServer, MailInteraction}

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    on_exit(fn ->
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
    end)

    :ok
  end

  describe "Gmail/Outlook shared-group / inbox relationship neutralization at screening" do
    test "reads collector leading to: header without scanning quoted body, preserves personal no-reply/notifications, and applies identically in pregate and screening" do
      now = ~U[2026-12-20 06:00:00Z]

      google_group_alert = %{
        "id" => "m-group-alert",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "app" => "Gmail",
        "title" => "[ALERT - Error] [P2][PROD][可用性] 录音转写反复失败",
        "url" => "https://mail.google.com/mail/u/0/#inbox/abc1",
        "excerpt" => "Alert firing on transcription worker",
        "relationship" => "awaiting_your_reply",
        "facts" => %{
          "sender" => "\"'Google Cloud Alerting' via Developer\" <developer@cue.surf>",
          "messageTimestamp" => "2026-12-20T05:50:00Z"
        },
        "context" => %{
          "scope" => "record_excerpt",
          "text" =>
            "sender: \"'Google Cloud Alerting' via Developer\" <developer@cue.surf>\nmessageText: Alert firing"
        },
        "arrivedAt" => now
      }

      # Same ordinary human sender Alice WITH vs WITHOUT real Gmail collector leading `to:` header.
      alice_shared_to = %{
        "id" => "m-alice-shared-to",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "app" => "Gmail",
        "title" => "Need ops review on cluster quota",
        "url" => "https://mail.google.com/mail/u/0/#inbox/abc2",
        "excerpt" => "Anyone on ops can take this.",
        "relationship" => "awaiting_your_reply",
        "facts" => %{
          "sender" => "Alice <alice@example.com>",
          "messageTimestamp" => "2026-12-20T05:51:00Z"
        },
        "context" => %{
          "scope" => "record_excerpt",
          "text" =>
            "sender: Alice <alice@example.com>\nto: ops@company.example\nmessageText: Anyone on ops can take this."
        },
        "arrivedAt" => now
      }

      # Direct email from Alice whose BODY quotes `to: ops@company.example` must NOT be marked group_or_shared.
      alice_direct_quoted_body = %{
        "id" => "m-alice-direct",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "app" => "Gmail",
        "title" => "Can you confirm the release date?",
        "url" => "https://mail.google.com/mail/u/0/#inbox/abc3",
        "excerpt" => "Let me know before 5pm.",
        "relationship" => "awaiting_your_reply",
        "facts" => %{
          "sender" => "Alice <alice@example.com>",
          "messageTimestamp" => "2026-12-20T05:52:00Z"
        },
        "context" => %{
          "scope" => "record_excerpt",
          "text" =>
            "sender: Alice <alice@example.com>\nmessageText: Earlier thread:\nto: ops@company.example\nPlease confirm."
        },
        "arrivedAt" => now
      }

      # Personal direct security email from no-reply@ and notifications@ must NOT be marked group_or_shared.
      personal_noreply = %{
        "id" => "m-personal-noreply",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "app" => "Gmail",
        "title" => "Security alert: new sign-in on Windows",
        "url" => "https://mail.google.com/mail/u/0/#inbox/abc4",
        "excerpt" => "A new sign-in to your Google Account.",
        "relationship" => "awaiting_your_reply",
        "facts" => %{
          "sender" => "Google <no-reply@accounts.google.com>",
          "messageTimestamp" => "2026-12-20T05:53:00Z"
        },
        "context" => %{
          "scope" => "record_excerpt",
          "text" =>
            "sender: Google <no-reply@accounts.google.com>\nmessageText: New sign-in detected."
        },
        "arrivedAt" => now
      }

      personal_notifications = %{
        "id" => "m-personal-notif",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "app" => "Gmail",
        "title" => "Review requested on PR #8285",
        "url" => "https://mail.google.com/mail/u/0/#inbox/abc5",
        "excerpt" => "Alice requested your review.",
        "relationship" => "awaiting_your_reply",
        "facts" => %{
          "sender" => "GitHub <notifications@github.com>",
          "messageTimestamp" => "2026-12-20T05:54:00Z"
        },
        "arrivedAt" => now
      }

      outlook_group_mail = %{
        "id" => "m-outlook-group",
        "sourceId" => "src-outlook",
        "toolkit" => "outlook",
        "app" => "Outlook",
        "title" => "[ALERT] API latency high",
        "url" => "https://outlook.office.com/mail/id/1",
        "excerpt" => "Latency > 2s",
        "relationship" => "your_recent_inbox_and_upcoming_events",
        "facts" => %{
          "sender" => "Monitoring <alerts@company.example>",
          "messageTimestamp" => "2026-12-20T05:55:00Z"
        },
        "arrivedAt" => now
      }

      outlook_calendar = %{
        "id" => "m-outlook-cal",
        "sourceId" => "src-outlook",
        "toolkit" => "outlook",
        "app" => "Outlook Calendar",
        "title" => "Weekly ops sync",
        "url" => "https://outlook.office.com/calendar/item/1",
        "excerpt" => "Team sync",
        "relationship" => "your_recent_inbox_and_upcoming_events",
        "facts" => %{
          "organizer" => "ops@company.example",
          "sender" => "ops@company.example",
          "start" => "2026-12-20T07:00:00Z",
          "end" => "2026-12-20T07:30:00Z"
        },
        "arrivedAt" => now
      }

      slack_dm = %{
        "id" => "m-slack",
        "sourceId" => "src-slack",
        "toolkit" => "slack",
        "app" => "Slack",
        "title" => "Can you check this?",
        "url" => "https://acme.slack.com/archives/D1/p1",
        "excerpt" => "Quick question",
        "relationship" => "awaiting_your_reply",
        "facts" => %{"sender" => "catsjuice"},
        "arrivedAt" => now
      }

      assert Screening.mail_addressing(google_group_alert) == "group_or_shared"
      assert Screening.mail_addressing(alice_shared_to) == "group_or_shared"
      assert Screening.mail_addressing(alice_direct_quoted_body) == nil
      assert Screening.mail_addressing(personal_noreply) == nil
      assert Screening.mail_addressing(personal_notifications) == nil
      assert Screening.mail_addressing(outlook_group_mail) == "group_or_shared"
      assert Screening.mail_addressing(slack_dm) == nil

      input =
        ProactiveCheck.attention_input(
          [
            google_group_alert,
            alice_shared_to,
            alice_direct_quoted_body,
            personal_noreply,
            personal_notifications,
            outlook_group_mail,
            outlook_calendar,
            slack_dm
          ],
          [],
          [],
          now
        )

      by_id = Map.new(input["candidates"], &{&1["id"], &1})

      assert by_id["m-group-alert"]["relationship"] == "group_or_shared_inbox"
      assert by_id["m-group-alert"]["mailAddressing"] == "group_or_shared"

      assert by_id["m-alice-shared-to"]["relationship"] == "group_or_shared_inbox"
      assert by_id["m-alice-shared-to"]["mailAddressing"] == "group_or_shared"

      assert by_id["m-alice-direct"]["relationship"] == "in_your_inbox"
      refute Map.has_key?(by_id["m-alice-direct"], "mailAddressing")

      assert by_id["m-personal-noreply"]["relationship"] == "in_your_inbox"
      refute Map.has_key?(by_id["m-personal-noreply"], "mailAddressing")

      assert by_id["m-personal-notif"]["relationship"] == "in_your_inbox"
      refute Map.has_key?(by_id["m-personal-notif"], "mailAddressing")

      assert by_id["m-outlook-group"]["relationship"] == "group_or_shared_inbox"
      assert by_id["m-outlook-group"]["mailAddressing"] == "group_or_shared"

      assert by_id["m-outlook-cal"]["relationship"] == "your_recent_inbox_and_upcoming_events"
      assert by_id["m-slack"]["relationship"] == "awaiting_your_reply"

      # Pregate sees the exact same neutralized relationship.
      assert get_in(Screening.pregate_request(google_group_alert, []), ["state", "relationship"]) ==
               "group_or_shared_inbox"

      assert get_in(Screening.pregate_request(alice_direct_quoted_body, []), [
               "state",
               "relationship"
             ]) == "in_your_inbox"

      # Full-mail merge preserves collector headers with an explicit `body:` delimiter so a
      # full body starting with `To: ops@company.example` never flips a direct mail into shared-group.
      direct_for_merge = %{
        "id" => "m-merge-direct",
        "messageId" => "msg-merge-direct",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "app" => "Gmail",
        "relationship" => "awaiting_your_reply",
        "facts" => %{"sender" => "Alice <alice@example.com>"},
        "context" => %{
          "scope" => "snippet",
          "text" => "sender: Alice <alice@example.com>\nmessageText: snippet"
        }
      }

      shared_for_merge = %{
        "id" => "m-merge-shared",
        "messageId" => "msg-merge-shared",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "app" => "Gmail",
        "relationship" => "awaiting_your_reply",
        "facts" => %{"sender" => "Alice <alice@example.com>"},
        "context" => %{
          "scope" => "snippet",
          "text" =>
            "sender: Alice <alice@example.com>\nto: ops@company.example\nmessageText: snippet"
        }
      }

      assert {:ok, merged_direct} =
               Delivery.merge_full_mail(direct_for_merge, %{
                 "messages" => [
                   %{
                     "message_id" => "msg-merge-direct",
                     "body" => "To: ops@company.example\nPlease confirm this directly."
                   }
                 ],
                 "attachments_read" => true,
                 "attachments" => []
               })

      assert {:ok, merged_shared} =
               Delivery.merge_full_mail(shared_for_merge, %{
                 "messages" => [
                   %{
                     "message_id" => "msg-merge-shared",
                     "body" => "Anyone on ops can handle this."
                   }
                 ],
                 "attachments_read" => true,
                 "attachments" => []
               })

      assert Screening.mail_addressing(merged_direct) == nil
      assert Screening.mail_addressing(merged_shared) == "group_or_shared"
    end
  end

  describe "deterministic [ALERT] already-resolved local settlement" do
    test "matches only original un-replied automated alerts from the exact same sender via pool_docs and batch, never suppressing human replies or mismatched senders" do
      now = ~U[2026-12-20 01:00:00Z]
      now_ms = DateTime.to_unix(now, :millisecond)

      subject_body = "[P2][PROD][可用性] 录音转写反复失败"
      auto_sender = "\"'Google Cloud Alerting' via Developer\" <developer@cue.surf>"
      same_group_human_sender = "\"'Alice' via Developer\" <developer@cue.surf>"
      same_group_other_auto_sender = "\"'PagerDuty' via Developer\" <developer@cue.surf>"
      bare_group_sender = "Developer <developer@cue.surf>"
      human_via_alerts_group = "\"'Alice' via Alerts\" <alerts@cue.surf>"
      other_auto_sender = "PagerDuty <alerts@pagerduty.example>"
      human_sender = "Alice <alice@example.com>"

      # Automated sender identity separates Google Group relay origin from group mailbox and
      # rejects human or bare-group senders (even when the group address itself is `alerts@...`).
      assert ProactiveOwnerContext.automated_alert_sender_identity(auto_sender) ==
               {:via, "google cloud alerting", "developer@cue.surf"}

      assert ProactiveOwnerContext.automated_alert_sender_identity(same_group_other_auto_sender) ==
               {:via, "pagerduty", "developer@cue.surf"}

      assert ProactiveOwnerContext.automated_alert_sender_identity(other_auto_sender) ==
               {:direct, "alerts@pagerduty.example"}

      assert ProactiveOwnerContext.automated_alert_sender_identity(same_group_human_sender) == nil
      assert ProactiveOwnerContext.automated_alert_sender_identity(bare_group_sender) == nil
      assert ProactiveOwnerContext.automated_alert_sender_identity(human_via_alerts_group) == nil
      assert ProactiveOwnerContext.automated_alert_sender_identity(human_sender) == nil

      # Re:/Fwd: prefixes are NEVER stripped on either side.
      assert ProactiveOwnerContext.normalized_alert_subject("[ALERT - Error] #{subject_body}") ==
               ProactiveOwnerContext.normalized_resolved_alert_subject(
                 "[RESOLVED - Error] #{subject_body}"
               )

      assert ProactiveOwnerContext.normalized_alert_subject("Re: [ALERT - Error] #{subject_body}") ==
               nil

      assert ProactiveOwnerContext.normalized_resolved_alert_subject(
               "Re: [RESOLVED - Error] #{subject_body}"
             ) == nil

      # Load anchors through the REAL ProactiveOwnerContext.load_resolved_alert_anchors/1 pool_docs loader.
      # Human/group-human/bare-group [RESOLVED] entries must be ignored; different automated origin
      # through the SAME Google Group keeps its own distinct key so it cannot close Google Cloud Alerting.
      group_spoof_subject = "[P2][PROD][可用性] 队列积压告警"
      group_other_monitor_subject = "[P2][PROD][可用性] API 5xx 升高"

      anchors =
        ProactiveOwnerContext.load_resolved_alert_anchors(%{
          pool_docs: [
            %{
              "toolkit" => "gmail",
              "source_id" => "src-gmail",
              "sender" => auto_sender,
              "title" => "[RESOLVED - Error] #{subject_body}",
              "message_timestamp" => "2026-12-19T18:22:00Z"
            },
            %{
              "toolkit" => "gmail",
              "source_id" => "src-gmail",
              "sender" => human_sender,
              "title" => "Re: [RESOLVED - Error] #{subject_body}",
              "message_timestamp" => "2026-12-19T18:30:00Z"
            },
            %{
              "toolkit" => "gmail",
              "source_id" => "src-gmail",
              "sender" => same_group_human_sender,
              "title" => "[RESOLVED - Error] #{group_spoof_subject}",
              "message_timestamp" => "2026-12-19T18:22:00Z"
            },
            %{
              "toolkit" => "gmail",
              "source_id" => "src-gmail",
              "sender" => bare_group_sender,
              "title" => "[RESOLVED - Error] #{group_spoof_subject}",
              "message_timestamp" => "2026-12-19T18:23:00Z"
            },
            %{
              "toolkit" => "gmail",
              "source_id" => "src-gmail",
              "sender" => same_group_other_auto_sender,
              "title" => "[RESOLVED - Error] #{group_other_monitor_subject}",
              "message_timestamp" => "2026-12-19T18:22:00Z"
            }
          ]
        })

      assert MapSet.new(Map.keys(anchors)) ==
               MapSet.new([
                 {"src-gmail", {:via, "google cloud alerting", "developer@cue.surf"},
                  "[p2][prod][可用性] 录音转写反复失败"},
                 {"src-gmail", {:via, "pagerduty", "developer@cue.surf"},
                  "[p2][prod][可用性] api 5xx 升高"}
               ])

      # 1. Superseded overnight deferred automated [ALERT] from same sender -> settles locally (0 LLM calls).
      stale_alert = %{
        "id" => "alert-stale",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "title" => "[ALERT - Error] #{subject_body}",
        "url" => "https://mail.google.com/mail/u/0/#inbox/a1",
        "excerpt" => "Alert firing",
        "priorAttention" => %{
          "wakeReason" => "budget_recheck",
          "previousOutcome" => "deferred"
        },
        "facts" => %{
          "sender" => auto_sender,
          "messageTimestamp" => "2026-12-19T18:10:00Z"
        },
        "arrivedAt" => ~U[2026-12-19 18:10:00Z]
      }

      # 2. Human reply BEFORE the 18:22 [RESOLVED] (18:15) asking owner for postmortem -> MUST escalate!
      human_reply_before_resolved = %{
        "id" => "alert-human-before-resolved",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "title" => "Re: [ALERT - Error] #{subject_body}",
        "url" => "https://mail.google.com/mail/u/0/#inbox/a-human-1815",
        "excerpt" => "Can you own the postmortem?",
        "facts" => %{
          "sender" => human_sender,
          "messageTimestamp" => "2026-12-19T18:15:00Z"
        },
        "arrivedAt" => ~U[2026-12-19 18:15:00Z],
        "members" => [
          stale_alert,
          %{
            "id" => "human-msg-1815",
            "sourceId" => "src-gmail",
            "toolkit" => "gmail",
            "title" => "Re: [ALERT - Error] #{subject_body}",
            "facts" => %{
              "sender" => human_sender,
              "messageTimestamp" => "2026-12-19T18:15:00Z"
            }
          }
        ]
      }

      # 3. Reopened [ALERT] at 18:25 MUST NOT be suppressed by human `Re: [RESOLVED]` at 18:30.
      reopened_alert =
        stale_alert
        |> Map.put("id", "alert-reopened")
        |> Map.put("url", "https://mail.google.com/mail/u/0/#inbox/a2")
        |> Map.delete("priorAttention")
        |> put_in(["facts", "messageTimestamp"], "2026-12-19T18:25:00Z")

      human_re_resolved_1830 = %{
        "id" => "human-re-resolved-1830",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "title" => "Re: [RESOLVED - Error] #{subject_body}",
        "url" => "https://mail.google.com/mail/u/0/#inbox/a-re-res",
        "excerpt" => "Still failing for some users!",
        "facts" => %{
          "sender" => human_sender,
          "messageTimestamp" => "2026-12-19T18:30:00Z"
        },
        "arrivedAt" => ~U[2026-12-19 18:30:00Z]
      }

      # 4. Same mailbox, identical title, DIFFERENT automated sender -> MUST NOT match!
      different_sender_alert =
        stale_alert
        |> Map.put("id", "alert-diff-sender")
        |> Map.put("url", "https://mail.google.com/mail/u/0/#inbox/a-diff-sender")
        |> Map.delete("priorAttention")
        |> put_in(["facts", "sender"], other_auto_sender)

      # 5. Different sourceId -> MUST NOT match!
      other_source_alert =
        stale_alert
        |> Map.put("id", "alert-other-src")
        |> Map.put("sourceId", "src-outlook")
        |> Map.delete("priorAttention")

      # 6. Missing receipt messageTimestamp -> fails open to LLM.
      undated_alert =
        stale_alert
        |> Map.put("id", "alert-undated")
        |> Map.delete("priorAttention")
        |> Map.put("facts", %{"sender" => auto_sender})

      # 7. Same-batch automated [RESOLVED] from identical sender supersedes earlier [ALERT].
      same_batch_alert = %{
        "id" => "alert-same-batch",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "title" => "[ALERT - Error] [P2][PROD][可用性] 平台模型账户余额不足",
        "url" => "https://mail.google.com/mail/u/0/#inbox/b1",
        "excerpt" => "Balance low",
        "facts" => %{"sender" => auto_sender, "messageTimestamp" => "2026-12-19T20:06:31Z"},
        "arrivedAt" => ~U[2026-12-19 20:06:31Z]
      }

      same_batch_resolved = %{
        "id" => "resolved-same-batch",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "title" => "[RESOLVED - Error] [P2][PROD][可用性] 平台模型账户余额不足",
        "url" => "https://mail.google.com/mail/u/0/#inbox/b2",
        "excerpt" => "Alert closed",
        "facts" => %{"sender" => auto_sender, "messageTimestamp" => "2026-12-19T20:20:00Z"},
        "arrivedAt" => ~U[2026-12-19 20:20:00Z]
      }

      # 8. Pool-loaded `[RESOLVED]` from Alice or PagerDuty via the SAME Google Group `<developer@cue.surf>`
      # MUST NOT close Google Cloud Alerting's `[ALERT]`.
      pool_same_group_human_alert =
        stale_alert
        |> Map.put("id", "alert-pool-same-group-human")
        |> Map.put("title", "[ALERT - Error] #{group_spoof_subject}")
        |> Map.put("url", "https://mail.google.com/mail/u/0/#inbox/g1")
        |> Map.delete("priorAttention")

      pool_same_group_other_monitor_alert =
        stale_alert
        |> Map.put("id", "alert-pool-same-group-other-monitor")
        |> Map.put("title", "[ALERT - Error] #{group_other_monitor_subject}")
        |> Map.put("url", "https://mail.google.com/mail/u/0/#inbox/g2")
        |> Map.delete("priorAttention")

      # 9. Same-batch `[RESOLVED]` from Alice or PagerDuty via the SAME Google Group `<developer@cue.surf>`
      # MUST NOT close Google Cloud Alerting's `[ALERT]` in the same batch either.
      batch_same_group_human_alert = %{
        "id" => "alert-batch-same-group-human",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "title" => "[ALERT - Error] [P2][PROD][可用性] 支付回调失败",
        "url" => "https://mail.google.com/mail/u/0/#inbox/g3",
        "excerpt" => "Webhook failing",
        "facts" => %{"sender" => auto_sender, "messageTimestamp" => "2026-12-19T20:10:00Z"},
        "arrivedAt" => ~U[2026-12-19 20:10:00Z]
      }

      batch_same_group_human_resolved = %{
        "id" => "resolved-batch-same-group-human",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "title" => "[RESOLVED - Error] [P2][PROD][可用性] 支付回调失败",
        "url" => "https://mail.google.com/mail/u/0/#inbox/g4",
        "excerpt" => "Alice says resolved",
        "facts" => %{
          "sender" => same_group_human_sender,
          "messageTimestamp" => "2026-12-19T20:22:00Z"
        },
        "arrivedAt" => ~U[2026-12-19 20:22:00Z]
      }

      batch_same_group_other_monitor_alert = %{
        "id" => "alert-batch-same-group-other-monitor",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "title" => "[ALERT - Error] [P2][PROD][可用性] 内存水位超限",
        "url" => "https://mail.google.com/mail/u/0/#inbox/g5",
        "excerpt" => "Memory > 95%",
        "facts" => %{"sender" => auto_sender, "messageTimestamp" => "2026-12-19T20:10:00Z"},
        "arrivedAt" => ~U[2026-12-19 20:10:00Z]
      }

      batch_same_group_other_monitor_resolved = %{
        "id" => "resolved-batch-same-group-other-monitor",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "title" => "[RESOLVED - Error] [P2][PROD][可用性] 内存水位超限",
        "url" => "https://mail.google.com/mail/u/0/#inbox/g6",
        "excerpt" => "PagerDuty closed",
        "facts" => %{
          "sender" => same_group_other_auto_sender,
          "messageTimestamp" => "2026-12-19T20:22:00Z"
        },
        "arrivedAt" => ~U[2026-12-19 20:22:00Z]
      }

      test_pid = self()

      ports = %{
        clock: %{now_ms: now_ms, at: now, monotonic_ms: fn -> 1_000 end},
        decide: :skip,
        llm: fn input, _opts ->
          [cand] = input["candidates"]
          send(test_pid, {:llm_called, cand["id"]})

          {:ok,
           %{
             "decision" => "briefing",
             "role" => "reference",
             "link" => "subscribed",
             "cost" => "",
             "due" => nil,
             "reversible" => true,
             "repeats" => false,
             "code" => false,
             "reason" => "Screened by LLM"
           }}
        end
      }

      {screened, meta} =
        Pipeline.screen_batch(
          [
            stale_alert,
            human_reply_before_resolved,
            reopened_alert,
            human_re_resolved_1830,
            different_sender_alert,
            other_source_alert,
            undated_alert,
            same_batch_alert,
            same_batch_resolved,
            pool_same_group_human_alert,
            pool_same_group_other_monitor_alert,
            batch_same_group_human_alert,
            batch_same_group_human_resolved,
            batch_same_group_other_monitor_alert,
            batch_same_group_other_monitor_resolved
          ],
          %{resolved_alert_anchors: anchors, statements: []},
          ports
        )

      by_id = Map.new(screened, fn {m, res} -> {m["id"], res} end)
      meta_by_id = Map.new(meta, &{&1.id, &1})

      assert {:ok, {:settle_local, "resolved", %{"alert_already_resolved" => true}}} =
               by_id["alert-stale"]

      assert meta_by_id["alert-stale"].stage == :alert_already_resolved

      assert {:ok, {:settle_local, "resolved", %{"alert_already_resolved" => true}}} =
               by_id["alert-same-batch"]

      assert meta_by_id["alert-same-batch"].stage == :alert_already_resolved

      refute_received {:llm_called, "alert-stale"}
      refute_received {:llm_called, "alert-same-batch"}

      assert_received {:llm_called, "alert-human-before-resolved"}
      assert_received {:llm_called, "alert-reopened"}
      assert_received {:llm_called, "human-re-resolved-1830"}
      assert_received {:llm_called, "alert-diff-sender"}
      assert_received {:llm_called, "alert-other-src"}
      assert_received {:llm_called, "alert-undated"}
      assert_received {:llm_called, "resolved-same-batch"}
      assert_received {:llm_called, "alert-pool-same-group-human"}
      assert_received {:llm_called, "alert-pool-same-group-other-monitor"}
      assert_received {:llm_called, "alert-batch-same-group-human"}
      assert_received {:llm_called, "alert-batch-same-group-other-monitor"}
    end
  end

  describe "MemberPortrait alert feedback unblocking" do
    test "allows [ALERT]/[P2]/Run failed titles into negative feedback while still blocking them from positive signals and blocking OTP and financial/password PII everywhere" do
      now_ms = DateTime.to_unix(~U[2026-12-20 06:00:00Z], :millisecond)
      old_ms = now_ms - 50 * 60 * 60 * 1_000

      alert_title = "[ALERT - Error] [P2][PROD][可用性] 录音转写反复失败"
      otp_title = "Your PopVPN verification code is 482913"
      bank_pii_title = "Your monthly bank statement is ready"

      # Positive personalSignals still exclude [ALERT]/[P2], OTP, and bank statement PII.
      pos_signals =
        MemberPortrait.personal_signals_from_items([
          %MemberSourceItem{
            source_id: "src-gmail",
            toolkit: "gmail",
            app: "Gmail",
            title: alert_title,
            excerpt: "Alert firing",
            url: "https://mail.google.com/mail/u/0/#inbox/p1",
            relationship: "awaiting_your_reply",
            facts: %{"messageTimestamp" => "2026-12-20T05:00:00Z"},
            provider_ids: %{"messageId" => "p1"},
            first_seen_at: ~U[2026-12-20 05:00:00Z]
          },
          %MemberSourceItem{
            source_id: "src-gmail",
            toolkit: "gmail",
            app: "Gmail",
            title: otp_title,
            excerpt: "Use 482913 to sign in",
            url: "https://mail.google.com/mail/u/0/#inbox/p2",
            relationship: "awaiting_your_reply",
            facts: %{"messageTimestamp" => "2026-12-20T05:01:00Z"},
            provider_ids: %{"messageId" => "p2"},
            first_seen_at: ~U[2026-12-20 05:01:00Z]
          },
          %MemberSourceItem{
            source_id: "src-gmail",
            toolkit: "gmail",
            app: "Gmail",
            title: bank_pii_title,
            excerpt: "Statement attached",
            url: "https://mail.google.com/mail/u/0/#inbox/p2b",
            relationship: "awaiting_your_reply",
            facts: %{"messageTimestamp" => "2026-12-20T05:01:30Z"},
            provider_ids: %{"messageId" => "p2b"},
            first_seen_at: ~U[2026-12-20 05:01:30Z]
          },
          %MemberSourceItem{
            source_id: "src-gmail",
            toolkit: "gmail",
            app: "Gmail",
            title: "Arc browser migration update",
            excerpt: "Export bookmarks before Dec 22",
            url: "https://mail.google.com/mail/u/0/#inbox/p3",
            relationship: "awaiting_your_reply",
            facts: %{"messageTimestamp" => "2026-12-20T05:02:00Z"},
            provider_ids: %{"messageId" => "p3"},
            first_seen_at: ~U[2026-12-20 05:02:00Z]
          }
        ])

      assert Enum.map(pos_signals, & &1["title"]) == ["Arc browser migration update"]

      # Negative feedback (dismissed pool + dismissed card + recurring ignored_automatic) retains
      # [ALERT]/[P2]/Run failed while still blocking OTP and bank/password PII across title/subject/samples.
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "alert-fb-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Alert Feedback Test"})
      {:ok, _p} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

      dismissed_alert_url = "https://mail.google.com/mail/u/0/#inbox/alert-pool-dismissed"
      dismissed_otp_url = "https://mail.google.com/mail/u/0/#inbox/otp-pool-dismissed"
      dismissed_bank_url = "https://mail.google.com/mail/u/0/#inbox/bank-pool-dismissed"

      for url <- [dismissed_alert_url, dismissed_otp_url, dismissed_bank_url] do
        assert {:ok, _} =
                 Recommendations.dismiss(owner, %{}, workspace["id"], "src-gmail", url)
      end

      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])
      owner_id = owner["id"]

      pool_items =
        for i <- 1..3 do
          %MemberSourceItem{
            source_id: "src-gmail",
            toolkit: "gmail",
            app: "Gmail",
            title: "#{alert_title} ##{i}",
            url: "https://mail.google.com/mail/u/0/#inbox/alert#{i}",
            facts: %{"sender" => "\"'Google Cloud Alerting' via Developer\" <developer@cue.surf>"}
          }
        end ++
          [
            %MemberSourceItem{
              source_id: "src-gmail",
              toolkit: "gmail",
              app: "Gmail",
              title: "Run failed: nightly-staging-deploy",
              url: dismissed_alert_url,
              facts: %{}
            },
            %MemberSourceItem{
              source_id: "src-gmail",
              toolkit: "gmail",
              app: "Gmail",
              title: otp_title,
              url: dismissed_otp_url,
              facts: %{}
            },
            %MemberSourceItem{
              source_id: "src-gmail",
              toolkit: "gmail",
              app: "Gmail",
              title: bank_pii_title,
              url: dismissed_bank_url,
              facts: %{}
            }
          ]

      interactions =
        Map.new(1..3, fn i ->
          {"k-alert-#{i}",
           %{
             "owner_id" => owner_id,
             "automatic" => true,
             "account_id" => "src-gmail",
             "state" => "active",
             "home_message_id" => "msg-alert-#{i}",
             "subject" => "#{alert_title} ##{i}",
             "source_url" => "https://mail.google.com/mail/u/0/#inbox/alert#{i}",
             "decision" => %{"decision" => "notify", "decided_at" => old_ms + i * 1_000},
             "changed_at" => old_ms + i * 1_000,
             "assessment" => %{"reversible" => true, "code" => false}
           }}
        end)
        |> Map.put("k-dismissed-alert", %{
          "owner_id" => owner_id,
          "automatic" => true,
          "account_id" => "src-gmail",
          "state" => "handled",
          "subject" => "[ALERT - Error] [P2][STG] DeepSeek low balance",
          "source_url" => "https://mail.google.com/mail/u/0/#inbox/alert-dismissed",
          "decision" => %{"decision" => "notify", "decided_at" => old_ms},
          "resolution" => %{"kind" => "card_dismissed"},
          "changed_at" => old_ms + 5_000,
          "assessment" => %{"reversible" => true, "code" => false}
        })
        |> Map.put("k-dismissed-otp", %{
          "owner_id" => owner_id,
          "automatic" => true,
          "account_id" => "src-gmail",
          "state" => "handled",
          "subject" => otp_title,
          "source_url" => "https://mail.google.com/mail/u/0/#inbox/otp-dismissed",
          "decision" => %{"decision" => "notify", "decided_at" => old_ms},
          "resolution" => %{"kind" => "card_dismissed"},
          "changed_at" => old_ms + 6_000,
          "assessment" => %{"reversible" => true, "code" => false}
        })
        |> Map.put("k-dismissed-bank", %{
          "owner_id" => owner_id,
          "automatic" => true,
          "account_id" => "src-gmail",
          "state" => "handled",
          "subject" => bank_pii_title,
          "source_url" => "https://mail.google.com/mail/u/0/#inbox/bank-dismissed",
          "decision" => %{"decision" => "notify", "decided_at" => old_ms},
          "resolution" => %{"kind" => "card_dismissed"},
          "changed_at" => old_ms + 7_000,
          "assessment" => %{"reversible" => true, "code" => false}
        })

      fb = MemberPortrait.feedback_signals(profile, pool_items, interactions, [], now_ms)

      assert Enum.any?(fb, fn s ->
               s["signal"] == "dismissed" and s["title"] == "Run failed: nightly-staging-deploy"
             end)

      assert Enum.any?(fb, fn s ->
               s["signal"] == "dismissed_card" and
                 s["subject"] == "[ALERT - Error] [P2][STG] DeepSeek low balance"
             end)

      ignored =
        Enum.find(fb, fn s ->
          s["signal"] == "ignored_automatic" and s["bucket"] == "sender:developer@cue.surf"
        end)

      assert ignored != nil
      assert ignored["count"] == 3
      assert Enum.any?(ignored["samples"], &String.contains?(&1, "[ALERT - Error]"))

      # Verify OTP and financial PII are absent from title, subject, and samples alike.
      refute Enum.any?(fb, fn s ->
               all_text =
                 Enum.join(
                   [s["title"] || "", s["subject"] || "" | List.wrap(s["samples"])],
                   " "
                 )

               all_text =~ "verification code" or all_text =~ "bank statement"
             end)
    end
  end

  describe "signal priority and uncapped delivery" do
    test "prioritizes named signals under handoff_limit=1 and routes multiple non-named signals without a 24h cap across direct_home and Router paths" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" =>
            "signal-uncapped-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Signal Uncapped Test"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])
      profile = profile |> Ecto.Changeset.change(timezone: "Asia/Singapore") |> Repo.update!()

      {:ok, workspace, ctx, home} = HomeMail.context(owner, %{}, workspace["default_group_id"])
      group_id = workspace["default_group_id"]
      owner_id = owner["id"]

      day1_dt = advance_to_local_time!("Asia/Singapore", 14, 0)
      day1_ms = DateTime.to_unix(day1_dt, :millisecond)

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src-slack",
        toolkit: "slack",
        app: "Slack",
        current_keys:
          ~w(sig-prio-amb sig-prio-named sig-batch-portrait sig-batch-authored sig-batch-account sig-router-2 sig-later-1 int-1),
        attempted_at: day1_dt,
        collected_at: day1_dt,
        baseline_at: day1_dt
      })

      # A. `handoff_limit: 1` proves `link == "named"` sorts ahead of an older non-named signal.
      rec_prio_amb = insert_pool_item!(profile.id, "sig-prio-amb", "Older bot update", day1_dt)

      rec_prio_named =
        insert_pool_item!(profile.id, "sig-prio-named", "Newer human mention", day1_dt)

      {:ok, conv_prio} = Conversations.get_group_conversation_record(group_id, home)
      {:ok, _hist, snap_prio} = ProactiveDirectHome.snapshot_history(group_id, home)

      assert {:ok, :routed} =
               Delivery.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv_prio,
                 [
                   signal_handoff(
                     rec_prio_amb,
                     "portrait",
                     "Older ambient update.",
                     DateTime.add(day1_dt, -600, :second)
                   ),
                   signal_handoff(
                     rec_prio_named,
                     "named",
                     "Human mentioned your fix.",
                     DateTime.add(day1_dt, -60, :second)
                   )
                 ],
                 day1_ms,
                 1,
                 snapshot_tail_seq: snap_prio
               )

      assert Repo.get!(MemberSourceItem, rec_prio_named.id).attention["outcome"] == "routed"
      assert is_nil(Repo.get!(MemberSourceItem, rec_prio_amb.id).attention)

      # B. Same check batch: multiple non-named signals (`portrait`, `authored`, `account`) all route.
      rec_batch_portrait =
        insert_pool_item!(profile.id, "sig-batch-portrait", "Portrait rollout update", day1_dt)

      rec_batch_authored =
        insert_pool_item!(profile.id, "sig-batch-authored", "Authored rollout update", day1_dt)

      rec_batch_account =
        insert_pool_item!(profile.id, "sig-batch-account", "Account rollout update", day1_dt)

      {:ok, conv_batch} = Conversations.get_group_conversation_record(group_id, home)
      {:ok, _hist, snap_batch} = ProactiveDirectHome.snapshot_history(group_id, home)

      assert {:ok, :routed} =
               Delivery.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv_batch,
                 [
                   signal_handoff(
                     rec_batch_portrait,
                     "portrait",
                     "Portrait signal landed.",
                     DateTime.add(day1_dt, -300, :second)
                   ),
                   signal_handoff(
                     rec_batch_authored,
                     "authored",
                     "Authored signal landed.",
                     DateTime.add(day1_dt, -240, :second)
                   ),
                   signal_handoff(
                     rec_batch_account,
                     "account",
                     "Account signal landed.",
                     DateTime.add(day1_dt, -180, :second)
                   )
                 ],
                 day1_ms,
                 3,
                 snapshot_tail_seq: snap_batch
               )

      assert Repo.get!(MemberSourceItem, rec_batch_portrait.id).attention["outcome"] == "routed"
      assert Repo.get!(MemberSourceItem, rec_batch_authored.id).attention["outcome"] == "routed"
      assert Repo.get!(MemberSourceItem, rec_batch_account.id).attention["outcome"] == "routed"

      assert_direct_home_signal_persisted!(group_id, home, rec_batch_portrait)
      assert_direct_home_signal_persisted!(group_id, home, rec_batch_authored)
      assert_direct_home_signal_persisted!(group_id, home, rec_batch_account)

      # C. Post-admission Router in-flight non-named signal does not cap subsequent non-named signals.
      router_key = MailInteraction.key("src-slack", "slack:C0FARVIEW/router-inflight")

      assert {:ok, _presented_router} =
               ConversationServer.mail_interaction(
                 group_id,
                 home,
                 owner_id,
                 workspace["router_agent_id"],
                 %{
                   "action" => "present",
                   "automatic" => true,
                   "pool" => "signal",
                   "assessment" => %{
                     "link" => "portrait",
                     "signal" => true,
                     "role" => "reference"
                   },
                   "key" => router_key,
                   "request_id" => "req-router-inflight-1",
                   "text" => "Router-mode non-named signal",
                   "subject" => "Router signal #1",
                   "account_id" => "src-slack",
                   "thread_id" => "slack:C0FARVIEW/router-inflight",
                   "message_id" => "v1",
                   "source_url" => "https://acme.slack.com/archives/C0FARVIEW/p999"
                 }
               )

      assert {:ok, conv_inflight} = Conversations.get_group_conversation_record(group_id, home)
      inflight_entry = MailInteraction.entries(conv_inflight)[router_key]
      assert inflight_entry["state"] == "active"
      assert is_nil(inflight_entry["decision"])
      assert is_nil(inflight_entry["pending"])

      rec_router_2 =
        insert_pool_item!(
          profile.id,
          "sig-router-2",
          "Second signal during Router in-flight",
          day1_dt
        )

      {:ok, _hist, snap_r2} = ProactiveDirectHome.snapshot_history(group_id, home)

      assert {:ok, :routed} =
               Delivery.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv_inflight,
                 [
                   signal_handoff(
                     rec_router_2,
                     "portrait",
                     "Routes alongside Router in-flight signal.",
                     day1_dt
                   )
                 ],
                 day1_ms,
                 3,
                 snapshot_tail_seq: snap_r2
               )

      assert Repo.get!(MemberSourceItem, rec_router_2.id).attention["outcome"] == "routed"
      assert_direct_home_signal_persisted!(group_id, home, rec_router_2)

      # D. 2 hours later (still within 24h): another non-named signal and an interrupt both route cleanly.
      SystemsClock.advance(2 * 3_600_000)
      later_dt = SystemsClock.utc_now()
      later_ms = DateTime.to_unix(later_dt, :millisecond)

      {:ok, conv_later} = Conversations.get_group_conversation_record(group_id, home)
      {:ok, _hist, snap_later} = ProactiveDirectHome.snapshot_history(group_id, home)

      rec_later_1 = insert_pool_item!(profile.id, "sig-later-1", "Later rollout update", later_dt)

      rec_int =
        insert_pool_item!(profile.id, "int-1", "Your Claude subscription ends Dec 24", later_dt)

      assert {:ok, :routed} =
               Delivery.route_screened(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv_later,
                 [
                   signal_handoff(rec_later_1, "portrait", "Later signal landed.", later_dt),
                   interrupt_handoff(rec_int, "Your Claude subscription ends Dec 24.", later_dt)
                 ],
                 later_ms,
                 3,
                 snapshot_tail_seq: snap_later
               )

      assert Repo.get!(MemberSourceItem, rec_int.id).attention["outcome"] == "routed"
      assert Repo.get!(MemberSourceItem, rec_later_1.id).attention["outcome"] == "routed"
      assert_direct_home_signal_persisted!(group_id, home, rec_later_1)
    end
  end

  test "the log says why each matter was disposed of, without the matter's text" do
    {:ok, owner} =
      Accounts.create_user(%{
        "email" => "dispose-log-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(owner, %{"name" => "Dispose Log Test"})
    {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])
    profile = profile |> Ecto.Changeset.change(timezone: "Asia/Singapore") |> Repo.update!()
    {:ok, workspace, ctx, home} = HomeMail.context(owner, %{}, workspace["default_group_id"])
    day = advance_to_local_time!("Asia/Singapore", 14, 0)

    Repo.insert!(%MemberSourceState{
      profile_id: profile.id,
      source_id: "src-slack",
      toolkit: "slack",
      app: "Slack",
      current_keys: ~w(unlinked named unclear failing late night),
      attempted_at: day,
      collected_at: day,
      baseline_at: day
    })

    log = fn screened, at, opts ->
      {:ok, conv} = Conversations.get_group_conversation_record(ctx.group_id, home)
      {:ok, _history, tail} = ProactiveDirectHome.snapshot_history(ctx.group_id, home)

      ExUnit.CaptureLog.capture_log(fn ->
        Delivery.route_screened(
          workspace,
          ctx,
          home,
          profile,
          conv,
          screened,
          DateTime.to_unix(at, :millisecond),
          3,
          [snapshot_tail_seq: tail] ++ opts
        )
      end)
      |> String.split("\n")
      |> Enum.filter(&(&1 =~ ~r/disposed|settled_invalid/))
      |> Enum.join("\n")
    end

    unlinked = insert_pool_item!(profile.id, "unlinked", "Private title", day)
    named = insert_pool_item!(profile.id, "named", "Private title", day)

    unclear =
      profile.id
      |> insert_pool_item!("unclear", "Private title", day)
      |> Ecto.Changeset.change(
        attention: %{"outcome" => "retry", "attempts" => 2, "failures" => 1}
      )
      |> Repo.update!()

    day_log =
      log.(
        [
          signal_handoff(unlinked, "none", "Private message", day),
          signal_handoff(named, "named", "Private message", day),
          {Delivery.view(unclear), {:ok, :unclear}}
        ],
        day,
        []
      )

    assert day_log =~ "outcome=:quiet reason=not_routable"
    assert day_log =~ "outcome=:routed reason=routed"
    assert day_log =~ "attempts=3 failures=1 reason=unclear"
    refute day_log =~ "Private"

    # Another consumer resolved the matter meanwhile: the late retry settles nothing.
    Repo.update_all(from(i in MemberSourceItem, where: i.id == ^unclear.id),
      set: [attention: %{"outcome" => "resolved"}]
    )

    assert log.([{Delivery.view(unclear), {:ok, :unclear}}], day, []) == ""

    # The job's time ends before the handoff starts, or once it holds the item's row.
    late = insert_pool_item!(profile.id, "late", "Private title", day)
    test_pid = self()

    for {left_ms, locked_ms} <- [{0, 0}, {12_000, 8_000}] do
      handler = {__MODULE__, :late, left_ms}

      :ok =
        :telemetry.attach(
          handler,
          [:comma, :repo, :query],
          fn _event, _measurements, %{query: query}, _config ->
            if self() == test_pid and query =~ "FOR SHARE" do
              :telemetry.detach(handler)
              SystemsClock.advance(locked_ms)
            end
          end,
          nil
        )

      late_log =
        log.([signal_handoff(late, "named", "Private message", day)], day,
          job_deadline_ms: SystemsClock.monotonic_time(:millisecond) + left_ms
        )

      :telemetry.detach(handler)
      assert late_log =~ "outcome=:deferred reason=out_of_time"
      assert length(String.split(late_log, "proactive_check disposed")) == 2
      refute late_log =~ "Private"
      assert is_nil(Repo.get!(MemberSourceItem, late.id).attention)
    end

    # A failed Home call returns an error that names the matter it was given.
    failing = insert_pool_item!(profile.id, "failing", "Private title", day)
    {matter, {:ok, {:handoff, item, message}}} = signal_handoff(failing, "named", "Private", day)
    item = Map.put(item, "reason", {"Private secret payload"})
    failed_log = log.([{matter, {:ok, {:handoff, item, message}}}], day, [])

    assert failed_log =~ "outcome=:error reason=route_failed"
    assert length(String.split(failed_log, "proactive_check disposed")) == 2
    refute failed_log =~ "Private"

    night = advance_to_local_time!("Asia/Singapore", 23, 30)
    held = insert_pool_item!(profile.id, "night", "Private title", night)
    night_log = log.([signal_handoff(held, "named", "Private message", night)], night, [])

    assert night_log =~ "outcome=:deferred reason=quiet_hours"
    refute night_log =~ "Private"
  end

  defp assert_direct_home_signal_persisted!(group_id, home, rec) do
    {:ok, conv} = Conversations.get_group_conversation_record(group_id, home)

    entry =
      conv
      |> MailInteraction.entries()
      |> Enum.find_value(fn {_k, v} -> if v["source_url"] == rec.url, do: v end)

    assert is_map(entry), "expected MailInteraction entry for #{rec.item_key}"
    assert entry["pool"] == "signal"
    assert get_in(entry, ["decision", "decision"]) == "notify"
    assert is_binary(entry["home_message_id"]) and entry["home_message_id"] != ""
  end

  defp insert_pool_item!(profile_id, key, title, dt) do
    Repo.insert!(%MemberSourceItem{
      profile_id: profile_id,
      source_id: "src-slack",
      toolkit: "slack",
      app: "Slack",
      item_key: key,
      fingerprint: "fp-#{key}",
      title: title,
      excerpt: title,
      url:
        "https://acme.slack.com/archives/C0FARVIEW/p#{SystemsRuntime.Proc.unique_integer([:positive])}",
      relationship: "posted_where_your_work_is",
      facts: %{"channelName" => "farview"},
      provider_ids: %{"threadTs" => key},
      baseline: false,
      first_seen_at: dt,
      last_seen_at: dt,
      changed_at: dt
    })
  end

  defp signal_handoff(record, link, message, arrived_at) do
    matter =
      record
      |> Delivery.view()
      |> Map.put("arrivedAt", arrived_at)

    item =
      matter
      |> Map.merge(%{
        "decision" => "signal",
        "role" => "reference",
        "urgency" => "normal",
        "reason" => "Relevant update",
        "assessment" => %{
          "role" => "reference",
          "link" => link,
          "cost" => "",
          "due" => nil,
          "reversible" => true,
          "repeats" => false,
          "code" => false,
          "signal" => true
        }
      })

    {matter, {:ok, {:handoff, item, message}}}
  end

  defp interrupt_handoff(record, message, arrived_at) do
    matter =
      record
      |> Delivery.view()
      |> Map.put("arrivedAt", arrived_at)

    item =
      matter
      |> Map.merge(%{
        "decision" => "interrupt",
        "role" => "act",
        "urgency" => "high",
        "reason" => "Subscription ends soon",
        "assessment" => %{
          "role" => "act",
          "link" => "account",
          "cost" => "Subscription expires Dec 24",
          "due" => "2026-12-24T00:00:00Z",
          "reversible" => false,
          "repeats" => false,
          "code" => false,
          "signal" => false
        }
      })

    {matter, {:ok, {:handoff, item, message}}}
  end

  defp advance_to_local_time!(timezone, hour, minute) do
    now = SystemsClock.utc_now()
    local = DateTime.shift_zone!(now, timezone)
    target_date = DateTime.to_date(local)
    {:ok, naive} = NaiveDateTime.new(target_date, Time.new!(hour, minute, 0))
    target_local = DateTime.from_naive!(naive, timezone)

    target_local =
      if DateTime.compare(target_local, local) == :lt,
        do: DateTime.add(target_local, 86_400, :second),
        else: target_local

    delta_ms = DateTime.diff(target_local, now, :millisecond)
    if delta_ms > 0, do: SystemsClock.advance(delta_ms)
    SystemsClock.utc_now()
  end
end
