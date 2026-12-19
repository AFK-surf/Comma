defmodule CommaWeb.ProactiveMorningBriefTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  import Comma.WorkspaceTestSupport
  import Ecto.Query

  alias Comma.{Accounts, OpenThreads, Recommendations, Repo}
  alias Comma.Data.{MemberSourceItem, MemberSourceState}
  alias CommaWeb.{HomeMail, ProactiveMorningBrief}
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

  describe "ProactiveMorningBrief" do
    test "stays strictly silent on an empty day and ignores non-scheduled Routine runs" do
      {_owner, workspace, profile, _ctx, home} = setup_owner_workspace("Asia/Shanghai")
      group_id = workspace["default_group_id"]
      now = ~U[2026-12-18 00:00:00.000000Z]

      assert {:ok, :not_scheduled} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-manual", trigger: "manual"},
                 %{},
                 "zh-CN",
                 now: now,
                 use_llm: false
               )

      assert {:ok, :empty} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-sched-empty", trigger: "schedule"},
                 %{},
                 "zh-CN",
                 now: now,
                 use_llm: false
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)
      refute Enum.any?(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))
    end

    test "aggregates overnight deferred items, today's non-solo meetings, open threads, and past-24h scope_brief_only items into one idempotent Home-only brief" do
      {owner, workspace, profile, ctx, home} = setup_owner_workspace("Asia/Shanghai")
      group_id = workspace["default_group_id"]
      # 2026-12-18 08:00 Asia/Shanghai == 2026-12-18 00:00 UTC
      now = ~U[2026-12-18 00:00:00.000000Z]
      now_ms = DateTime.to_unix(now, :millisecond)

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            },
            %{
              "connectionId" => "src_gcal",
              "toolkit" => "googlecalendar",
              "appId" => "googlecalendar",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      # 1) Overnight deferred item (3 hours ago)
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        item_key: "def_1",
        url: "https://acme.slack.com/archives/C01234567/p1795000001000100",
        app: "Slack",
        title: "Approve release v2.4 hotfix",
        excerpt: "Waiting on your go/no-go before noon",
        relationship: "mentioned_you",
        facts: %{"channelName" => "release"},
        fingerprint: "v3:def1",
        baseline: false,
        attention: %{
          "outcome" => "deferred",
          "role" => "act",
          "reason" => "Deferred during quiet hours",
          "at" => now_ms - 3 * 3_600_000
        },
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      # 2) Past-24h scope_brief_only downgraded item (and negative control: scope_muted excluded!)
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        item_key: "bo_1",
        url: "https://acme.slack.com/archives/C01234568/p1795000002000100",
        app: "Slack",
        title: "Weekly marketing digest",
        excerpt: "Campaign clicks up 12%",
        relationship: "in_watched_channel",
        facts: %{"channelName" => "marketing"},
        fingerprint: "v3:bo1",
        baseline: false,
        attention: %{
          "outcome" => "quiet",
          "role" => "reference",
          "at" => now_ms - 5 * 3_600_000,
          "assessment" => %{
            "scope_brief_only" => true,
            "scope_label" => "#marketing"
          }
        },
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        item_key: "muted_1",
        url: "https://acme.slack.com/archives/C01234569/p1795000003000100",
        app: "Slack",
        title: "Muted noisy bot spam",
        excerpt: "Ignored noise",
        relationship: "in_watched_channel",
        facts: %{"channelName" => "noise"},
        fingerprint: "v3:m1",
        baseline: false,
        attention: %{
          "outcome" => "quiet",
          "role" => "reference",
          "at" => now_ms - 2 * 3_600_000,
          "assessment" => %{"scope_muted" => true}
        },
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        current_keys: ~w(def_1 bo_1 muted_1),
        collected_at: now,
        baseline_at: now,
        attempted_at: now
      })

      # Negative control: items from a disconnected/disabled source must NOT leak into the brief.
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_disabled_slack",
        toolkit: "slack",
        item_key: "disabled_1",
        url: "https://acme.slack.com/archives/C01234570/p1795000004000100",
        app: "Slack",
        title: "Disconnected workspace secret",
        excerpt: "Should never appear",
        relationship: "mentioned_you",
        facts: %{"channelName" => "private"},
        fingerprint: "v3:dis1",
        baseline: false,
        attention: %{
          "outcome" => "deferred",
          "role" => "act",
          "reason" => "Deferred before disconnect",
          "at" => now_ms - 3_600_000
        },
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_disabled_slack",
        toolkit: "slack",
        app: "Slack",
        current_keys: ["disabled_1"],
        collected_at: now,
        baseline_at: now,
        attempted_at: now
      })

      # Negative control: active Home MailInteraction entries from a disabled source or code pool
      # must NEVER leak into the morning brief.
      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "key" => MailInteraction.key("src_disabled_gmail", "t_disabled"),
          "owner_id" => owner["id"],
          "account_id" => "src_disabled_gmail",
          "channel" => "gmail",
          "thread_id" => "t_disabled",
          "message_id" => "m_disabled",
          "subject" => "Disabled Gmail thread",
          "text" => "Disabled Gmail thread",
          "source_url" => "https://mail.google.com/mail/u/0/#inbox/disabled_1",
          "automatic" => true,
          "urgency" => "high",
          "pool" => "ordinary",
          "request_id" => "req-brief-disabled-home"
        })

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "key" => MailInteraction.key("src_slack", "t_code"),
          "owner_id" => owner["id"],
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "t_code",
          "message_id" => "m_code",
          "subject" => "Your verification code is 123-456",
          "text" => "Your verification code is 123-456",
          "source_url" => "https://acme.slack.com/archives/C01234567/p1795000099000100",
          "automatic" => true,
          "urgency" => "critical",
          "pool" => "code",
          "request_id" => "req-brief-code-home"
        })

      # 3) Today's non-solo meeting at 10:00 Asia/Shanghai (02:00 UTC) + solo focus block (excluded)
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_gcal",
        toolkit: "googlecalendar",
        item_key: "mtg_1",
        url: "https://calendar.google.com/event?eid=design_review",
        app: "Google Calendar",
        title: "Q1 Roadmap Design Review",
        excerpt: "Align on Q1 milestones",
        relationship: "your_recent_inbox_and_upcoming_events",
        facts: %{
          "start" => %{"dateTime" => "2026-12-18T02:00:00Z"},
          "end" => %{"dateTime" => "2026-12-18T03:00:00Z"},
          "attendeeCount" => 3,
          "attendeesSummary" => "Alice, Bob"
        },
        fingerprint: "v3:mtg1",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_gcal",
        toolkit: "googlecalendar",
        item_key: "mtg_solo",
        url: "https://calendar.google.com/event?eid=solo_focus",
        app: "Google Calendar",
        title: "Solo Focus Block",
        excerpt: "",
        relationship: "your_recent_inbox_and_upcoming_events",
        facts: %{
          "start" => %{"dateTime" => "2026-12-18T04:00:00Z"},
          "end" => %{"dateTime" => "2026-12-18T05:00:00Z"},
          "attendeeCount" => 0
        },
        fingerprint: "v3:solo",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_gcal",
        toolkit: "googlecalendar",
        item_key: "mtg_midnight_next_day",
        url: "https://calendar.google.com/event?eid=next_day_midnight",
        app: "Google Calendar",
        title: "Tomorrow Midnight Kickoff",
        excerpt: "",
        relationship: "your_recent_inbox_and_upcoming_events",
        facts: %{
          "start" => %{"dateTime" => "2026-12-18T16:00:00Z"},
          "end" => %{"dateTime" => "2026-12-18T16:30:00Z"},
          "attendeeCount" => 3
        },
        fingerprint: "v3:midnight_next",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_gcal",
        toolkit: "googlecalendar",
        app: "Google Calendar",
        current_keys: ~w(mtg_1 mtg_solo mtg_midnight_next_day),
        collected_at: now,
        baseline_at: now,
        attempted_at: now
      })

      # 4) Actionable open thread (promised, due today) + negative control OTP open thread
      {:ok, %{open: 2}} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "C01234567:1795000000.000100",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Send updated pricing sheet to Ian",
              "quote" => "I'll send the sheet tomorrow",
              "counterpart" => "Ian",
              "url" => "https://acme.slack.com/archives/C01234567/p1795000000000100",
              "due_on" => ~D[2026-12-18],
              "evidence_at" => DateTime.add(now, -20 * 3_600, :second)
            },
            %{
              "thread_key" => "C01234567:1795000000.000200",
              "kind" => "promised",
              "status" => "open",
              "summary" => "跟进登录验证码 123-456",
              "quote" => "验证码 123-456",
              "counterpart" => "Ops",
              "url" => "https://acme.slack.com/archives/C01234567/p1795000000000200",
              "due_on" => ~D[2026-12-18],
              "evidence_at" => DateTime.add(now, -2 * 3_600, :second)
            }
          ],
          now: now
        )

      # Even if optional LLM polish attempts markdown-label URL smuggling, deliver/5 falls back
      # cleanly to the verified deterministic template!
      bad_llm = fn _msgs, _opts ->
        {:ok,
         %{
           "message" =>
             "See [https://evil.invalid/phish](https://acme.slack.com/archives/C01234567/p1795000001000100) today!"
         }}
      end

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-sched-1", trigger: "schedule"},
                 %{},
                 "zh-CN",
                 now: now,
                 llm_fn: bad_llm
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msgs =
        Enum.filter(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      assert length(brief_msgs) == 1
      [brief_msg] = brief_msgs
      assert brief_msg["delivery_filter"] == %{"participant_ids" => []}
      text = Enum.find(brief_msg["content"], &(&1["type"] == "text"))["text"]

      assert text =~ "2026-12-18"
      assert text =~ "Approve release v2.4 hotfix"
      assert text =~ "10:00"
      assert text =~ "Q1 Roadmap Design Review"
      assert text =~ "Send updated pricing sheet to Ian"
      assert text =~ "Weekly marketing digest"
      refute text =~ "Solo Focus Block"
      refute text =~ "Tomorrow Midnight Kickoff"
      refute text =~ "Muted noisy bot spam"
      refute text =~ "Disconnected workspace secret"
      refute text =~ "Disabled Gmail thread"
      refute text =~ "123-456"
      refute text =~ "evil.invalid"
      assert String.length(text) <= 900

      # Structured no_wake router_context app_event persisted for Home follow-up continuity.
      ctx_event =
        Enum.find(
          msgs,
          &(get_in(&1, ["metadata", "event_type"]) == "proactive_morning_brief_posted")
        )

      assert is_map(ctx_event)
      assert get_in(ctx_event, ["metadata", "context_only"]) == true
      refute inspect(ctx_event) =~ "123-456"
      refute inspect(ctx_event) =~ "Tomorrow Midnight Kickoff"

      # Zero new MailInteraction.entries pollution: only the 2 pre-seeded entries remain.
      {:ok, home_conv} = Conversations.get_group_conversation_record(group_id, home)
      assert 2 == map_size(MailInteraction.entries(home_conv))

      # Idempotency per local date: second run on same local date does NOT duplicate.
      assert {:ok, :already_delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-sched-2", trigger: "schedule"},
                 %{},
                 "zh-CN",
                 now: now,
                 use_llm: false
               )

      # Automatic messages OFF -> skipped on next local day.
      {:ok, _} =
        ConversationServer.configure_proactive(
          group_id,
          home,
          owner["id"],
          false,
          "req-off-brief"
        )

      next_day = DateTime.add(now, 86_400, :second)

      assert {:ok, :skipped} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-sched-next", trigger: "schedule"},
                 %{},
                 "zh-CN",
                 now: next_day,
                 use_llm: false
               )
    end

    test "uses valid URL-verified LLM polish when provided and skips multi-member team workspaces" do
      {owner, workspace, profile, _ctx, home} = setup_owner_workspace("UTC")
      group_id = workspace["default_group_id"]
      now = ~U[2026-12-18 08:00:00.000000Z]

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack_2",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      {:ok, %{open: 1}} =
        OpenThreads.record(
          profile.id,
          "src_slack_2",
          "slack",
          [
            %{
              "thread_key" => "C09999999:1795000000.000100",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Share launch checklist with Maya",
              "quote" => "Will share today",
              "counterpart" => "Maya",
              "url" => "https://acme.slack.com/archives/C09999999/p1795000000000100",
              "due_on" => ~D[2026-12-18],
              "evidence_at" => DateTime.add(now, -3_600, :second)
            }
          ],
          now: now
        )

      good_llm = fn _msgs, _opts ->
        {:ok,
         %{
           "message" =>
             "Morning! One follow-up due today: [Share launch checklist with Maya](https://acme.slack.com/archives/C09999999/p1795000000000100)."
         }}
      end

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-good-llm", trigger: "schedule"},
                 %{},
                 "en",
                 now: now,
                 llm_fn: good_llm
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msg =
        Enum.find(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      text = Enum.find(brief_msg["content"], &(&1["type"] == "text"))["text"]
      assert text =~ "Morning! One follow-up due today:"
      assert text =~ "https://acme.slack.com/archives/C09999999/p1795000000000100"

      # Multi-member team workspace is skipped (personal brief stays sole-owner only).
      {:ok, teammate} =
        Accounts.create_user(%{
          "email" =>
            "teammate-brief-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      {:ok, _member} =
        Comma.Repo.insert(%Comma.Data.WorkspaceMembership{
          workspace_id: workspace["id"],
          user_id: teammate["id"],
          role: "member",
          status: "active"
        })

      next_day = DateTime.add(now, 86_400, :second)

      assert {:ok, :skipped} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-team-skip", trigger: "schedule"},
                 %{},
                 "en",
                 now: next_day,
                 use_llm: false
               )

      assert is_map(owner)
    end

    test "rejects empty header-only LLM polish, skips if a used source is disabled mid-polish, repairs router_context on retry, and bounds remaining_today_ms strictly to local midnight" do
      {_owner, workspace, profile, _ctx, home} = setup_owner_workspace("Asia/Shanghai")
      group_id = workspace["default_group_id"]
      now = ~U[2026-12-18 00:00:00.000000Z]

      # At 23:40 Asia/Shanghai (15:40 UTC), remaining_today_ms must be 20 min, not 1h.
      late_utc = ~U[2026-12-18 15:40:00.000000Z]
      {:ok, late_local} = DateTime.shift_zone(late_utc, "Asia/Shanghai")

      assert 20 * 60_000 ==
               ProactiveMorningBrief.remaining_today_ms(
                 late_local,
                 "Asia/Shanghai",
                 DateTime.to_unix(late_utc, :millisecond)
               )

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_mid_1",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      {:ok, %{open: 1}} =
        OpenThreads.record(
          profile.id,
          "src_mid_1",
          "slack",
          [
            %{
              "thread_key" => "C08888888:1795000000.000100",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Send launch summary to Leo",
              "quote" => "Will send today",
              "counterpart" => "Leo",
              "url" => "https://acme.slack.com/archives/C08888888/p1795000000000100",
              "due_on" => ~D[2026-12-18],
              "evidence_at" => DateTime.add(now, -3_600, :second)
            }
          ],
          now: now
        )

      # Header-only polish is rejected -> falls back to verified deterministic template,
      # and router_context failure is repaired on retry without duplicating Home message.
      header_only_llm = fn _, _ -> {:ok, %{"message" => "**今日晨报（2026-12-18）**"}} end

      assert {:error, {:router_context_failed, :unavailable}} =
               ProactiveMorningBrief.deliver(
                 workspace,
                 profile,
                 %{id: "run-hdr", trigger: "schedule"},
                 "zh-CN",
                 now: now,
                 llm_fn: header_only_llm,
                 ctx_fn: fn _, _, _, _ -> {:error, :unavailable} end
               )

      assert {:ok, :already_delivered} =
               ProactiveMorningBrief.deliver(
                 workspace,
                 profile,
                 %{id: "run-hdr-retry", trigger: "schedule"},
                 "zh-CN",
                 now: now,
                 use_llm: false
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msgs =
        Enum.filter(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      assert length(brief_msgs) == 1
      text = Enum.find(hd(brief_msgs)["content"], &(&1["type"] == "text"))["text"]
      assert text =~ "Send launch summary to Leo"

      assert 1 ==
               Enum.count(
                 msgs,
                 &(get_in(&1, ["metadata", "event_type"]) == "proactive_morning_brief_posted")
               )

      # Disabling the used source mid-polish skips delivery cleanly on the next day.
      next_day = DateTime.add(now, 86_400, :second)

      disabling_llm = fn _, _ ->
        profile
        |> Ecto.Changeset.change(%{sources: []})
        |> Repo.update!()

        {:ok,
         %{
           "message" =>
             "Morning: [Send launch summary to Leo](https://acme.slack.com/archives/C08888888/p1795000000000100)"
         }}
      end

      assert {:ok, :skipped} =
               ProactiveMorningBrief.deliver(
                 workspace,
                 profile,
                 %{id: "run-disable-mid", trigger: "schedule"},
                 "en",
                 now: next_day,
                 llm_fn: disabling_llm
               )
    end

    test "Oban worker retries router_context repair once with pinned local_date, and skips repair if a winning source was disabled before retry" do
      {_owner, _workspace, profile, _ctx, home} = setup_owner_workspace("Asia/Shanghai")
      now = ~U[2026-12-18 00:00:00.000000Z]
      parent = SystemsRuntime.Proc.self()

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_oban_1",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      {:ok, %{open: 1}} =
        OpenThreads.record(
          profile.id,
          "src_oban_1",
          "slack",
          [
            %{
              "thread_key" => "C07777777:1795000000.000100",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Send API spec to Nina",
              "quote" => "Sending today",
              "counterpart" => "Nina",
              "url" => "https://acme.slack.com/archives/C07777777/p1795000000000100",
              "due_on" => ~D[2026-12-18],
              "evidence_at" => DateTime.add(now, -3_600, :second)
            }
          ],
          now: now
        )

      # Scheduled Routine publication enqueues one deduplicated Oban job pinned to 2026-12-18.
      assert {:ok, job} =
               ProactiveMorningBrief.maybe_enqueue(
                 profile,
                 %{id: "run-oban-1", trigger: "schedule"},
                 "en",
                 now: now
               )

      assert {:ok, _} =
               ProactiveMorningBrief.maybe_enqueue(
                 profile,
                 %{id: "run-oban-dup", trigger: "schedule"},
                 "en",
                 now: now
               )

      assert 1 ==
               Repo.aggregate(
                 from(j in Oban.Job,
                   where:
                     j.worker == "CommaWeb.ProactiveMorningBrief" and
                       fragment("?->>'profile_id' = ?", j.args, ^profile.id)
                 ),
                 :count
               )

      llm_fn = fn _, _ ->
        SystemsRuntime.Proc.send(parent, :oban_brief_llm)

        {:ok,
         %{
           "message" =>
             "Morning! Follow up: [Send API spec to Nina](https://acme.slack.com/archives/C07777777/p1795000000000100)"
         }}
      end

      # Attempt 1: Home commits, router_context fails -> worker returns error for Oban retry.
      assert {:error, {:router_context_failed, :unavailable}} =
               ProactiveMorningBrief.perform_job(job,
                 now: now,
                 llm_fn: llm_fn,
                 ctx_fn: fn _, _, _, _ -> {:error, :unavailable} end
               )

      assert_received :oban_brief_llm

      # Attempt 2: transient Home read error (:unavailable) propagates as retryable error
      # instead of collapsing to :ok/:skipped.
      assert {:error, :unavailable} =
               ProactiveMorningBrief.perform_job(job,
                 now: now,
                 llm_fn: llm_fn,
                 automatic_fn: fn _, _ -> {:error, :unavailable} end
               )

      refute_received :oban_brief_llm

      # Attempt 3: recovers and repairs router_context cleanly with ZERO second LLM call.
      assert :ok = ProactiveMorningBrief.perform_job(job, now: now, llm_fn: llm_fn)
      refute_received :oban_brief_llm

      {:ok, ws} = Comma.Workspaces.get(profile.workspace_id)
      group_id = ws["default_group_id"]
      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      assert 1 ==
               Enum.count(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      assert 1 ==
               Enum.count(
                 msgs,
                 &(get_in(&1, ["metadata", "event_type"]) == "proactive_morning_brief_posted")
               )

      # Next day: if Home committed and router_context failed, disabling the winning source
      # before Oban retry MUST skip router_context repair (never leak disabled source to Router).
      next_day = DateTime.add(now, 86_400, :second)

      assert {:ok, job2} =
               ProactiveMorningBrief.maybe_enqueue(
                 profile,
                 %{id: "run-oban-2", trigger: "schedule"},
                 "en",
                 now: next_day
               )

      assert {:error, {:router_context_failed, :unavailable}} =
               ProactiveMorningBrief.perform_job(job2,
                 now: next_day,
                 use_llm: false,
                 ctx_fn: fn _, _, _, _ -> {:error, :unavailable} end
               )

      profile
      |> Ecto.Changeset.change(%{sources: []})
      |> Repo.update!()

      assert :ok =
               ProactiveMorningBrief.perform_job(job2,
                 now: next_day,
                 use_llm: false,
                 ctx_fn: fn _, _, _, _ ->
                   SystemsRuntime.Proc.send(parent, :unexpected_disabled_repair_ctx)
                   {:ok, %{}}
                 end
               )

      refute_received :unexpected_disabled_repair_ctx
    end

    test "parses Outlook naive dateTime + timeZone meetings via ProactiveKernel (keeping same-day 10:05 and excluding next-day 00:00)" do
      {_owner, workspace, profile, _ctx, home} = setup_owner_workspace("UTC")
      group_id = workspace["default_group_id"]
      now = ~U[2026-12-18 08:00:00.000000Z]

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_outlook_cal",
              "toolkit" => "outlook",
              "appId" => "outlook",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_outlook_cal",
        toolkit: "outlook",
        item_key: "out_same_day",
        url: "https://outlook.office.com/calendar/item/same_day",
        app: "Outlook",
        title: "Outlook Architecture Sync",
        excerpt: "",
        relationship: "your_recent_inbox_and_upcoming_events",
        facts: %{
          "start" => %{"dateTime" => "2026-12-18T10:05:00", "timeZone" => "UTC"},
          "end" => %{"dateTime" => "2026-12-18T10:35:00", "timeZone" => "UTC"},
          "attendeeCount" => 3
        },
        fingerprint: "v3:out_same",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_outlook_cal",
        toolkit: "outlook",
        item_key: "out_next_midnight",
        url: "https://outlook.office.com/calendar/item/next_mid",
        app: "Outlook",
        title: "Outlook Next Day Midnight",
        excerpt: "",
        relationship: "your_recent_inbox_and_upcoming_events",
        facts: %{
          "start" => %{"dateTime" => "2026-12-19T00:00:00", "timeZone" => "UTC"},
          "end" => %{"dateTime" => "2026-12-19T00:30:00", "timeZone" => "UTC"},
          "attendeeCount" => 3
        },
        fingerprint: "v3:out_next",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_outlook_cal",
        toolkit: "outlook",
        app: "Outlook",
        current_keys: ~w(out_same_day out_next_midnight),
        collected_at: now,
        baseline_at: now,
        attempted_at: now
      })

      assert {:ok, :delivered} =
               ProactiveMorningBrief.deliver(
                 workspace,
                 profile,
                 %{id: "run-outlook-cal", trigger: "schedule"},
                 "en",
                 now: now,
                 use_llm: false
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msg =
        Enum.find(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      text = Enum.find(brief_msg["content"], &(&1["type"] == "text"))["text"]
      assert text =~ "10:05"
      assert text =~ "Outlook Architecture Sync"
      refute text =~ "Outlook Next Day Midnight"
    end

    test "excludes digitless mail OTP subjects, strips Slack angle-bracket links cleanly, deduplicates open threads against pending decisions, and truncates summaries cleanly" do
      {owner, _workspace, profile, ctx, home} = setup_owner_workspace("Asia/Shanghai")
      now = ~U[2026-12-18 01:00:00.000000Z]
      now_ms = DateTime.to_unix(now, :millisecond)
      {:ok, ws} = Comma.Workspaces.get(profile.workspace_id)
      group_id = ws["default_group_id"]

      profile =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_mail",
              "toolkit" => "gmail",
              "appId" => "gmail",
              "enabled" => true
            },
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            }
          ]
        })
        |> Repo.update!()

      # 1. Digitless HTML-only OTP mail in active MailInteraction (must be excluded).
      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "key" => MailInteraction.key("src_mail", "otp_thread_1"),
          "owner_id" => owner["id"],
          "account_id" => "src_mail",
          "channel" => "gmail",
          "thread_id" => "otp_thread_1",
          "message_id" => "otp_msg_1",
          "subject" => "Your PopVPN Verification Code",
          "text" => "Your PopVPN Verification Code",
          "automatic" => true,
          "urgency" => "high",
          "pool" => "ordinary",
          "source_url" => "https://mail.google.com/mail/u/0/#inbox/otp1",
          "request_id" => "present:otp1"
        })

      # 2. Active Slack item with raw <https://...> link and long English summary (no <> leftover, clean ellipsis).
      slack_url = "https://afk-ai.slack.com/archives/C01234567/p1797569118357699"
      sl_key = MailInteraction.key("src_slack", "sl_thread_1")

      {:ok, p_slack} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "key" => sl_key,
          "owner_id" => owner["id"],
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "sl_thread_1",
          "message_id" => "sl_msg_1",
          "subject" => "已合入并出包：修复 PR：<https://github.com/AFK-surf/Cue/pull/8094> \uE005",
          "text" => "已合入并出包：修复 PR：<https://github.com/AFK-surf/Cue/pull/8094> \uE005",
          "automatic" => true,
          "urgency" => "high",
          "pool" => "ordinary",
          "source_url" => slack_url,
          "request_id" => "present:sl1"
        })

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "notify",
          "key" => sl_key,
          "generation" => p_slack["generation"],
          "request_id" => "notify:sl1",
          "reason" =>
            "claude-monoid reported that both Windows and macOS installers finished building cleanly"
        })

      # 3. Active Gmail matter that ALSO exists in OpenThreads -> must appear once, not twice.
      shared_url = "https://mail.google.com/mail/u/0/#inbox/shared_netflix_1"

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "key" => MailInteraction.key("src_mail", "nf_thread_1"),
          "owner_id" => owner["id"],
          "account_id" => "src_mail",
          "channel" => "gmail",
          "thread_id" => "nf_thread_1",
          "message_id" => "nf_msg_1",
          "subject" => "Reactivate Netflix subscription",
          "text" => "Reactivate Netflix subscription",
          "automatic" => true,
          "urgency" => "high",
          "pool" => "ordinary",
          "source_url" => shared_url,
          "request_id" => "present:nf1"
        })

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_mail",
        toolkit: "gmail",
        app: "Gmail",
        current_keys: [],
        collected_at: now,
        baseline_at: now,
        attempted_at: now
      })

      {:ok, %{open: 2}} =
        OpenThreads.record(
          profile.id,
          "src_mail",
          "gmail",
          [
            %{
              "thread_key" => "nf_thread_1",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Reactivate Netflix subscription",
              "quote" => "Reactivate Netflix subscription",
              "counterpart" => "Netflix",
              "url" => shared_url,
              "due_on" => ~D[2026-12-19],
              "evidence_at" => now
            },
            %{
              "thread_key" => "otp_thread_2",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Your OTP",
              "quote" => "Your OTP",
              "counterpart" => "Auth",
              "url" => "https://mail.google.com/mail/u/0/#inbox/your_otp_1",
              "due_on" => ~D[2026-12-19],
              "evidence_at" => now
            }
          ],
          now: now
        )

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        current_keys: [],
        collected_at: now,
        baseline_at: now,
        attempted_at: now
      })

      {:ok, %{open: 3}} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "sl_thread_query_variant",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Same Slack message with thread_ts query",
              "quote" => "Same Slack message",
              "counterpart" => "Monoid",
              "url" => slack_url <> "?thread_ts=1797561096.162839&cid=C01234567",
              "due_on" => ~D[2026-12-19],
              "evidence_at" => now
            }
          ],
          now: now
        )

      {:ok, conv} = Conversations.get_group_conversation_record(group_id, home)
      local_now = DateTime.shift_zone!(now, "Asia/Shanghai")

      sections =
        ProactiveMorningBrief.gather_sections(
          profile,
          conv,
          now,
          now_ms,
          local_now,
          "Asia/Shanghai"
        )

      # Digitless OTP mail excluded; duplicate OpenThread URL excluded.
      refute Enum.any?(sections.pending_decisions, &(&1["title"] =~ "PopVPN"))
      assert sections.open_threads == []

      {:ok, rendered} = ProactiveMorningBrief.render_deterministic(sections, "2026-12-18", true)
      refute rendered =~ "PopVPN"
      refute rendered =~ "<>"
      refute rendered =~ "\uE005"
      assert rendered =~ "…"
      refute rendered =~ "finished buildin\n"
    end

    test "excludes signal and prep matters from pending_decisions without shadowing matching open_threads" do
      {owner, workspace, profile, ctx, home} = setup_owner_workspace("Asia/Shanghai")
      group_id = workspace["default_group_id"]
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      profile =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            }
          ]
        })
        |> Repo.update!()

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        current_keys: ["deferred_signal_1", "deferred_ordinary_1"],
        collected_at: now,
        baseline_at: now,
        attempted_at: now
      })

      signal_url = "https://afk-ai.slack.com/archives/C0BAJ7A71H8/p1797584733356529"
      prep_url = "https://calendar.google.com/calendar/event?eid=meeting-prep-1"
      legacy_signal_url = "https://afk-ai.slack.com/archives/C0BAJ7A71H8/p1797584733359999"
      decision_url = "https://afk-ai.slack.com/archives/C0CS287C316/p1797583807334609"
      deferred_signal_url = "https://afk-ai.slack.com/archives/C0C8DGLFR5G/p1797584841263739"
      deferred_ordinary_url = "https://afk-ai.slack.com/archives/C0C8DGLFR5G/p1797584841263999"

      # 1. Active Home MailInteraction with pool="signal" must NOT enter pending_decisions
      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "automatic" => true,
          "key" => MailInteraction.key("src_slack", "mi_signal_1"),
          "owner_id" => owner["id"],
          "request_id" => "req_signal_1",
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "mi_signal_1",
          "message_id" => "msg_signal_1",
          "subject" => "Windows cutover live (FYI status update)",
          "source_url" => signal_url,
          "pool" => "signal",
          "urgency" => "normal",
          "decision" => "signal",
          "reason" => "Cutover shipped; asks nothing of owner",
          "assessment" => %{"signal" => true, "role" => "reference"},
          "text" => "Windows cutover is live."
        })

      # 2. Active Home MailInteraction with pool="prep" must NOT enter pending_decisions
      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "automatic" => true,
          "key" => MailInteraction.key("src_slack", "mi_prep_1"),
          "owner_id" => owner["id"],
          "request_id" => "req_prep_1",
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "mi_prep_1",
          "message_id" => "msg_prep_1",
          "subject" => "Stand-up in 20 minutes",
          "source_url" => prep_url,
          "pool" => "prep",
          "urgency" => "normal",
          "decision" => "signal",
          "reason" => "Pre-meeting brief",
          "assessment" => %{"prep" => true, "signal" => true},
          "text" => "Stand-up starts soon."
        })

      # 2b. Legacy nil-pool MailInteraction with assessment.signal=true must NOT enter pending_decisions
      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "automatic" => true,
          "key" => MailInteraction.key("src_slack", "mi_legacy_signal_1"),
          "owner_id" => owner["id"],
          "request_id" => "req_legacy_signal_1",
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "mi_legacy_signal_1",
          "message_id" => "msg_legacy_signal_1",
          "subject" => "Beta build shipped cleanly",
          "source_url" => legacy_signal_url,
          "urgency" => "normal",
          "decision" => "signal",
          "reason" => "Status update only",
          "assessment" => %{"signal" => true},
          "text" => "Beta shipped."
        })

      # 3. Active Home MailInteraction with pool="ordinary" MUST enter pending_decisions
      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "automatic" => true,
          "key" => MailInteraction.key("src_slack", "mi_decision_1"),
          "owner_id" => owner["id"],
          "request_id" => "req_decision_1",
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "mi_decision_1",
          "message_id" => "msg_decision_1",
          "subject" => "Approve PR #13780 for tonight's release?",
          "source_url" => decision_url,
          "pool" => "ordinary",
          "urgency" => "high",
          "decision" => "interrupt",
          "reason" => "Waiting on owner release decision",
          "assessment" => %{"role" => "act"},
          "text" => "Need your go/no-go."
        })

      # 4. Deferred MemberSourceItem with pool="signal" must NOT enter pending_decisions,
      # while an ordinary deferred MemberSourceItem in the same SQL result MUST enter.
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        item_key: "deferred_signal_1",
        fingerprint: "fp_deferred_signal_1",
        title: "Long SMS fix deployed",
        excerpt: "Status report only",
        url: deferred_signal_url,
        relationship: "mentioned_you",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now,
        attention: %{
          "outcome" => "deferred",
          "pool" => "signal",
          "decision" => "signal",
          "reason" => "quiet_hours",
          "at" => now_ms - 60_000,
          "assessment" => %{"signal" => true}
        }
      })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        item_key: "deferred_ordinary_1",
        fingerprint: "fp_deferred_ordinary_1",
        title: "Sign off staging rollback checklist",
        excerpt: "Waiting on your go/no-go before window closes",
        url: deferred_ordinary_url,
        relationship: "mentioned_you",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now,
        attention: %{
          "outcome" => "deferred",
          "pool" => "ordinary",
          "decision" => "interrupt",
          "reason" => "quiet_hours",
          "at" => now_ms - 120_000,
          "assessment" => %{"role" => "act"}
        }
      })

      # Verify SQL layer returns both deferred rows before gather_pending_decisions filters signal out.
      deferred_keys =
        profile.id
        |> Comma.MemberSourceItems.recent_deferred_items(now_ms - 86_400_000, 12)
        |> Enum.map(& &1.item_key)
        |> MapSet.new()

      assert deferred_keys == MapSet.new(["deferred_signal_1", "deferred_ordinary_1"])

      # 5. Real OpenThread on the same URL as the excluded signal item must NOT be shadowed
      {:ok, %{open: 1}} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "ot_not_shadowed_by_signal",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Confirm Mac cutover timeline next week",
              "quote" => "I will confirm Mac cutover next week",
              "counterpart" => "Team",
              "url" => signal_url,
              "due_on" => Date.add(DateTime.to_date(now), 4),
              "evidence_at" => now
            }
          ],
          now: now
        )

      {:ok, conv} = Conversations.get_group_conversation_record(group_id, home)
      local_now = DateTime.shift_zone!(now, "Asia/Shanghai")

      sections =
        ProactiveMorningBrief.gather_sections(
          profile,
          conv,
          now,
          now_ms,
          local_now,
          "Asia/Shanghai"
        )

      assert MapSet.new(Enum.map(sections.pending_decisions, & &1["url"])) ==
               MapSet.new([decision_url, deferred_ordinary_url])

      refute deferred_signal_url in Enum.map(sections.pending_decisions, & &1["url"])
      assert Enum.map(sections.open_threads, & &1["url"]) == [signal_url]
    end

    test "render_deterministic balances budget across non-empty sections so verbose decisions never crowd out meetings or open_threads" do
      long_summary =
        "Detailed review context that fills the 70-character summary cap cleanly for budget testing"

      sections = %{
        pending_decisions:
          for i <- 1..3 do
            %{
              "title" =>
                "Pending decision item number #{i} with long realistic Slack subject text",
              "url" =>
                "https://afk-ai.slack.com/archives/C0CS287C316/p179758380733460#{i}?thread_ts=1797473579.55767#{i}",
              "summary" => long_summary
            }
          end,
        meetings: [
          %{
            "time" => "10:30",
            "title" => "Weekly product sync",
            "url" => "https://calendar.google.com/calendar/event?eid=sync-1030",
            "attendees" => "Alex, Sam"
          },
          %{
            "time" => "14:00",
            "title" => "Architecture review",
            "url" => "https://calendar.google.com/calendar/event?eid=arch-1400",
            "attendees" => "Lena"
          }
        ],
        open_threads: [
          %{
            "summary" => "Arc is sunsetting in 7 days — export spaces",
            "url" => "https://outlook.live.com/owa/?ItemID=arc-sunset-2026-12-22",
            "counterpart" => "Arc",
            "due_on" => "2026-12-22"
          },
          %{
            "summary" => "Build new kernel host version",
            "url" => "https://afk-ai.slack.com/archives/C0BEVT4QPC7/p1797575404363639",
            "counterpart" => "catsjuice",
            "due_on" => nil
          }
        ],
        brief_only_items: [
          %{
            "scope_label" => "#builds",
            "title" => "Nightly build digest",
            "url" => "https://afk-ai.slack.com/archives/C0BUILDS001/p1797580000000001"
          }
        ]
      }

      {:ok, rendered} = ProactiveMorningBrief.render_deterministic(sections, "2026-12-18", false)

      assert String.length(rendered) <= 900
      assert rendered =~ "Needs decision:"
      assert rendered =~ "Pending decision item number 1"
      assert rendered =~ "Today's meetings:"
      assert rendered =~ "10:30"
      assert rendered =~ "Open commitments & follow-ups:"
      assert rendered =~ "Arc is sunsetting"
      assert rendered =~ "Rolled into brief (past 24h):"
      assert rendered =~ "Nightly build digest"
      refute String.ends_with?(rendered, ":")
    end

    test "excludes items dismissed on desktop (tr_dismiss) within the past 24 hours" do
      {owner, workspace, profile, ctx, home} = setup_owner_workspace("Asia/Shanghai")
      group_id = workspace["default_group_id"]
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      profile =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            }
          ]
        })
        |> Repo.update!()

      dismissed_url = "https://afk-ai.slack.com/archives/C0CS287C316/p1797583807334609"
      kept_url = "https://afk-ai.slack.com/archives/C0CS287C316/p1797583807334700"

      # Record a desktop tr_observe + tr_dismiss for dismissed_url
      root_key = "rk1:" <> String.duplicate("9", 32)
      mail_key = MailInteraction.tr_key(root_key)

      {:ok, observed} =
        ConversationServer.mail_tr(group_id, home, owner["id"], %{
          "action" => "tr_observe",
          "key" => mail_key,
          "root_key" => root_key,
          "anchor" => "slack:afk-ai/C0CS287C316/1797583807.334609",
          "title" => "Dismissed desktop thread",
          "source_url" => dismissed_url,
          "evidence_rev" => "rev1",
          "edges" => [],
          "reopen" => false
        })

      {:ok, _} =
        ConversationServer.mail_tr(group_id, home, owner["id"], %{
          "action" => "tr_dismiss",
          "key" => mail_key,
          "intent_epoch" => observed["message_id"]
        })

      # Add two active Home matters: one matching dismissed_url, one different
      for {id, url, subj} <- [
            {"mi_dismissed", dismissed_url, "Already dismissed on desktop"},
            {"mi_kept", kept_url, "Still needs attention"}
          ] do
        {:ok, _} =
          ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
            "action" => "present",
            "automatic" => true,
            "key" => MailInteraction.key("src_slack", id),
            "owner_id" => owner["id"],
            "request_id" => "req_" <> id,
            "account_id" => "src_slack",
            "channel" => "slack",
            "thread_id" => id,
            "message_id" => "msg_" <> id,
            "subject" => subj,
            "source_url" => url,
            "pool" => "ordinary",
            "urgency" => "normal",
            "decision" => "notify",
            "reason" => "Needs owner review",
            "assessment" => %{"role" => "decision"},
            "text" => subj
          })
      end

      # Also add an OpenThread matching dismissed_url (with query params)
      {:ok, _} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "sl_desktop_dismissed",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Desktop dismissed promise",
              "quote" => "Desktop dismissed promise",
              "counterpart" => "Alex",
              "url" => dismissed_url <> "?thread_ts=1797583807.334609",
              "due_on" => DateTime.to_date(now),
              "evidence_at" => now
            }
          ],
          now: now
        )

      {:ok, conv} = Conversations.get_group_conversation_record(group_id, home)
      local_now = DateTime.shift_zone!(now, "Asia/Shanghai")

      sections =
        ProactiveMorningBrief.gather_sections(
          profile,
          conv,
          now,
          now_ms,
          local_now,
          "Asia/Shanghai"
        )

      refute Enum.any?(sections.pending_decisions, &(&1["url"] == dismissed_url))
      assert Enum.any?(sections.pending_decisions, &(&1["url"] == kept_url))
      assert sections.open_threads == []

      # B1 + N5: Feishu openChatId & Gmail fragment only suppress the dismissed item, not siblings;
      # brief_only_items also excludes desktop-dismissed URLs.
      feishu_a = "https://applink.feishu.cn/client/chat/open?openChatId=oc_dismissed_a"
      feishu_b = "https://applink.feishu.cn/client/chat/open?openChatId=oc_kept_b"
      gmail_a = "https://mail.google.com/mail/u/0/#inbox/msg_dismissed_a"
      gmail_b = "https://mail.google.com/mail/u/0/#inbox/msg_kept_b"

      for {tag, rk, url} <- [
            {"fa", "rk1:" <> String.duplicate("c", 32), feishu_a},
            {"ga", "rk1:" <> String.duplicate("d", 32), gmail_a}
          ] do
        mk = MailInteraction.tr_key(rk)

        {:ok, obs} =
          ConversationServer.mail_tr(group_id, home, owner["id"], %{
            "action" => "tr_observe",
            "key" => mk,
            "root_key" => rk,
            "anchor" => "github:afk-surf/cue/issues/1",
            "title" => "Dismissed " <> tag,
            "source_url" => url,
            "evidence_rev" => "rev1",
            "edges" => [],
            "reopen" => false
          })

        {:ok, _} =
          ConversationServer.mail_tr(group_id, home, owner["id"], %{
            "action" => "tr_dismiss",
            "key" => mk,
            "intent_epoch" => obs["message_id"]
          })
      end

      for {id, url, subj} <- [
            {"mi_feishu_a", feishu_a, "Feishu A dismissed"},
            {"mi_feishu_b", feishu_b, "Feishu B kept"},
            {"mi_gmail_a", gmail_a, "Gmail A dismissed"},
            {"mi_gmail_b", gmail_b, "Gmail B kept"}
          ] do
        {:ok, _} =
          ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
            "action" => "present",
            "automatic" => true,
            "key" => MailInteraction.key("src_slack", id),
            "owner_id" => owner["id"],
            "request_id" => "req_" <> id,
            "account_id" => "src_slack",
            "channel" => "slack",
            "thread_id" => id,
            "message_id" => "msg_" <> id,
            "subject" => subj,
            "source_url" => url,
            "pool" => "ordinary",
            "urgency" => "normal",
            "decision" => "notify",
            "reason" => "Needs owner review",
            "assessment" => %{"role" => "decision"},
            "text" => subj
          })
      end

      # brief_only_items: dismissed_url excluded, kept_url retained
      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        current_keys: ["brief_dismissed", "brief_kept"],
        collected_at: now,
        baseline_at: now,
        attempted_at: now
      })

      {:ok, _} =
        Repo.insert(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_slack",
          toolkit: "slack",
          app: "Slack",
          item_key: "brief_dismissed",
          fingerprint: "fp_brief_dismissed",
          title: "Brief item dismissed on desktop",
          url: dismissed_url,
          first_seen_at: now,
          last_seen_at: now,
          changed_at: now,
          attention: %{
            "decision" => "briefing",
            "reason" => "scope_brief_only",
            "assessment" => %{"scope_brief_only" => true},
            "at" => now_ms
          }
        })

      {:ok, _} =
        Repo.insert(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_slack",
          toolkit: "slack",
          app: "Slack",
          item_key: "brief_kept",
          fingerprint: "fp_brief_kept",
          title: "Brief item still relevant",
          url: kept_url,
          first_seen_at: now,
          last_seen_at: now,
          changed_at: now,
          attention: %{
            "decision" => "briefing",
            "reason" => "scope_brief_only",
            "assessment" => %{"scope_brief_only" => true},
            "at" => now_ms
          }
        })

      {:ok, conv2} = Conversations.get_group_conversation_record(group_id, home)

      sections2 =
        ProactiveMorningBrief.gather_sections(
          profile,
          conv2,
          now,
          now_ms,
          local_now,
          "Asia/Shanghai"
        )

      refute Enum.any?(sections2.pending_decisions, &(&1["url"] in [feishu_a, gmail_a]))
      assert Enum.any?(sections2.pending_decisions, &(&1["url"] == feishu_b))
      assert Enum.any?(sections2.pending_decisions, &(&1["url"] == gmail_b))
      refute Enum.any?(sections2.brief_only_items, &(&1["url"] == dismissed_url))
      assert Enum.any?(sections2.brief_only_items, &(&1["url"] == kept_url))
    end
  end

  defp setup_owner_workspace(timezone) do
    {:ok, owner} =
      Accounts.create_user(%{
        "email" => "morning-brief-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(owner, %{"name" => "Morning Brief Test"})
    {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

    {:ok, profile} =
      profile
      |> Ecto.Changeset.change(%{timezone: timezone})
      |> Repo.update()

    {:ok, workspace, ctx, home} = HomeMail.context(owner, %{}, workspace["default_group_id"])
    {owner, workspace, profile, ctx, home}
  end
end
