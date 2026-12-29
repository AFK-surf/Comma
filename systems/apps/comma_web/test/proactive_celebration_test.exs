defmodule CommaWeb.ProactiveCelebrationTest do
  @moduledoc """
  Behavioral tests for Comma's unified proactive human moments (`ProactiveMoment`):
  celebration, relief, transition, loved_one, and delight — covering ingestion,
  obligation priority, timing/timezone wakeups, expiry guards, Router escalation,
  ProactiveImage billing gate, cross-source deduplication, unread fallback
  image protection, and Morning Brief / OpenThreads isolation & return-from-away.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  import Comma.WorkspaceTestSupport

  alias Comma.{Accounts, OpenThreads, Recommendations, Repo}
  alias Comma.Data.{MemberSourceItem, MemberSourceState}

  alias CommaWeb.{
    HomeMail,
    ProactiveAttentionSource,
    ProactiveCheck,
    ProactiveDirectHome,
    ProactiveImage,
    ProactiveMoment,
    ProactiveMorningBrief,
    ProactiveUnreadFallback,
    UpcomingMeetings
  }

  alias CommaWeb.ProactiveCheck.{Closure, Delivery, QuietHours}
  alias SalixIM.MailInteraction
  alias SalixStore.ProactiveKernel

  # 2026-12-28 02:00:00Z = 2026-12-28 10:00:00 Asia/Shanghai
  @now ~U[2026-12-28 02:00:00.000000Z]
  @now_ms DateTime.to_unix(@now, :millisecond)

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

  describe "all-day and OOO calendar invariants" do
    test "Outlook isAllDay events at T00:00:00Z are not treated as started and preserve literal local date" do
      outlook_bday = %{
        "toolkit" => "outlook",
        "relationship" => "your_upcoming_events",
        "facts" => %{
          "isAllDay" => true,
          "start" => %{"dateTime" => "2026-12-28T00:00:00.0000000", "timeZone" => "UTC"},
          "end" => %{"dateTime" => "2026-12-29T00:00:00.0000000", "timeZone" => "UTC"}
        }
      }

      refute ProactiveAttentionSource.started_calendar_event?(
               outlook_bday,
               ~U[2026-12-28 15:00:00Z]
             )

      assert ProactiveAttentionSource.all_day_calendar_event?(outlook_bday)

      assert {:ok, ~D[2026-12-28]} ==
               ProactiveAttentionSource.calendar_event_date(outlook_bday, "America/Los_Angeles")
    end

    test "Google Calendar birthday and outOfOffice events bypass pre-gate and never pretend to be meetings" do
      google_bday = %{
        "toolkit" => "googlecalendar",
        "relationship" => "your_upcoming_events",
        "facts" => %{
          "allDay" => true,
          "eventType" => "birthday",
          "birthdayProperties" => %{"type" => "self"},
          "start" => %{"date" => "2026-12-28"},
          "end" => %{"date" => "2026-12-29"}
        }
      }

      google_ooo = %{
        "toolkit" => "googlecalendar",
        "relationship" => "your_upcoming_events",
        "facts" => %{
          "eventType" => "outOfOffice",
          "attendeeCount" => 1,
          "start" => %{"dateTime" => "2026-12-28T01:00:00Z"},
          "end" => %{"dateTime" => "2026-12-28T09:00:00Z"}
        }
      }

      assert ProactiveCheck.bypass_jev_pregate?(google_bday)
      assert ProactiveCheck.bypass_jev_pregate?(google_ooo)

      refute ProactiveAttentionSource.started_calendar_event?(
               google_bday,
               ~U[2026-12-28 18:00:00Z]
             )

      refute ProactiveAttentionSource.started_calendar_event?(
               google_ooo,
               ~U[2026-12-28 02:00:00Z]
             )

      # Neither birthday nor timed outOfOffice blocks delivery as an active meeting or triggers meeting prep.
      assert :free == ProactiveKernel.active_meeting_end_ms([google_ooo["facts"]], @now_ms)
      assert [] == ProactiveKernel.upcoming_meetings([google_ooo["facts"]], @now_ms - 3_000_000)

      assert {:ok, ~D[2026-12-28]} ==
               ProactiveAttentionSource.calendar_event_date(google_bday, "America/New_York")
    end
  end

  describe "obligation priority and screening guardrails across all 5 moment kinds" do
    test "co-occurring actionable obligation always wins over moment flag so deadlines are never swallowed" do
      matter = %{
        "id" => "mail-bday-and-contract",
        "sourceId" => "ca_gmail",
        "toolkit" => "gmail",
        "title" => "Happy birthday! Please sign the contract by 5pm",
        "url" => "https://mail.google.com/mail/u/0/#inbox/bday-contract",
        "facts" => %{"messageTimestamp" => "2026-12-28T01:30:00Z"},
        "arrivedAt" => @now
      }

      answer = %{
        "id" => "mail-bday-and-contract",
        "decision" => "interrupt",
        "role" => "act",
        "link" => "named",
        "moment" => "celebration",
        "momentKey" => "birthday",
        "eventDate" => "2026-12-28",
        "cost" => "Contract signature window closes at 17:00",
        "due" => "2026-12-28T09:00:00Z",
        "reversible" => false,
        "message" => "Please sign the contract by 5pm today."
      }

      assert {:ok, {:handoff, item, "Please sign the contract by 5pm today."}} =
               ProactiveCheck.decide(answer, matter, @now, [], timezone: "Asia/Shanghai")

      assert item["role"] == "act"
      refute ProactiveMoment.moment?(item)
      assert item["assessment"]["cost"] == "Contract signature window closes at 17:00"
      assert item["assessment"]["reversible"] == false
      assert QuietHours.reserve_eligible?(item, @now)
    end

    test "celebration: today hands off, future wakes at 09:00 local, unknown keys fall back to personal_win" do
      matter = %{
        "id" => "cal-bday-today",
        "sourceId" => "ca_gcal",
        "toolkit" => "googlecalendar",
        "relationship" => "your_upcoming_events",
        "title" => "Happy birthday!",
        "url" => "https://calendar.google.com/event/bday-today",
        "facts" => %{
          "allDay" => true,
          "eventType" => "birthday",
          "birthdayProperties" => %{"type" => "self"},
          "start" => %{"date" => "2026-12-28"},
          "end" => %{"date" => "2026-12-29"}
        },
        "arrivedAt" => @now
      }

      answer = %{
        "id" => "cal-bday-today",
        "decision" => "interrupt",
        "role" => "calendar",
        "link" => "named",
        "moment" => "celebration",
        "momentKey" => "birthday",
        "eventDate" => "2026-12-28",
        "message" => "Today is your birthday."
      }

      assert {:ok, {:handoff, item, "Today is your birthday."}} =
               ProactiveCheck.decide(answer, matter, @now, [], timezone: "Asia/Shanghai")

      assert item["role"] == "calendar"
      assert item["assessment"]["moment"] == "celebration"
      assert item["assessment"]["moment_key"] == "birthday"
      assert item["assessment"]["event_date"] == "2026-12-28"
      refute Map.has_key?(item["assessment"], "celebration")
      refute Map.has_key?(item["assessment"], "occasion")
      assert QuietHours.routable?(item)
      refute QuietHours.reserve_eligible?(item, @now)
      assert QuietHours.pool_for(item, @now) == "ordinary"

      # Future milestone with out-of-enum key normalizes cleanly to personal_win and wakes at 09:00 local.
      future_matter =
        matter
        |> Map.put("id", "cal-anniv-future")
        |> put_in(["facts", "start", "date"], "2026-12-30")
        |> put_in(["facts", "end", "date"], "2026-12-31")

      future_answer = %{
        "id" => "cal-anniv-future",
        "decision" => "interrupt",
        "role" => "calendar",
        "link" => "named",
        "moment" => "celebration",
        "momentKey" => "custom_unlisted_milestone",
        "eventDate" => "2026-12-30",
        "message" => "Big day!"
      }

      assert {:ok, {:settle, "briefing", future_assessment}} =
               ProactiveCheck.decide(future_answer, future_matter, @now, [],
                 timezone: "Asia/Shanghai"
               )

      assert future_assessment["moment"] == "celebration"
      assert future_assessment["moment_key"] == "personal_win"
      assert future_assessment["quiet_reason"] == "tracked_future_due"
      assert future_assessment["veto"] == "future_moment"

      # 2026-12-30 09:00:00+08:00 == 2026-12-30 01:00:00Z
      expected_wake_ms = DateTime.to_unix(~U[2026-12-30 01:00:00Z], :millisecond)

      assert QuietHours.due_wake_for(future_matter, future_assessment, @now_ms, "Asia/Shanghai") ==
               expected_wake_ms
    end

    test "relief: App Store Connect approval hands off when fresh and drops when stale" do
      asc_matter = %{
        "id" => "asc-approved",
        "sourceId" => "app_store_connect:default",
        "toolkit" => "app_store_connect",
        "title" => "Comma 2.4 Ready for Sale",
        "url" => "https://appstoreconnect.apple.com/apps/123/appstore",
        "arrivedAt" => @now
      }

      answer = %{
        "id" => "asc-approved",
        "decision" => "interrupt",
        "role" => "reference",
        "link" => "account",
        "moment" => "relief",
        "momentKey" => "comma_2_4_live",
        "message" => "Comma 2.4 is approved and Ready for Sale."
      }

      assert {:ok, {:handoff, item, "Comma 2.4 is approved and Ready for Sale."}} =
               ProactiveCheck.decide(answer, asc_matter, @now, [], timezone: "Asia/Shanghai")

      assert item["assessment"]["moment"] == "relief"
      assert item["assessment"]["moment_key"] == "comma_2_4_live"
      assert item["role"] == "reference"
      refute QuietHours.reserve_eligible?(item, @now)

      stale_asc = Map.put(asc_matter, "arrivedAt", DateTime.add(@now, -30 * 3_600, :second))

      assert {:ok, {:settle, "briefing", stale_assessment}} =
               ProactiveCheck.decide(answer, stale_asc, @now, [], timezone: "Asia/Shanghai")

      assert stale_assessment["veto"] == "stale_moment"
      refute ProactiveMoment.moment?(stale_assessment)
    end

    test "transition: early-morning flight pulls to 20:00 prior evening, parses naive local eventAt, and promotes briefing when window opens" do
      # Early-morning flight: 2026-12-29 07:30+08:00 == 2026-12-28 23:30:00Z.
      # Naive local timestamp without offset must interpret in member's timezone (Asia/Shanghai),
      # pulling 04:30+08:00 (quiet hours) back to 2026-12-28 20:00+08:00 (12:00Z).
      morning_flight = %{
        "id" => "flight-early",
        "sourceId" => "ca_gmail",
        "toolkit" => "gmail",
        "title" => "Flight JL872 confirmation",
        "url" => "https://mail.google.com/mail/u/0/#inbox/jl872",
        "facts" => %{"messageTimestamp" => "2026-12-28T01:00:00Z"},
        "arrivedAt" => @now
      }

      naive_answer = %{
        "id" => "flight-early",
        "decision" => "briefing",
        "role" => "reference",
        "link" => "account",
        "moment" => "transition",
        "momentKey" => "flight_jl872",
        "eventAt" => "2026-12-29T07:30",
        "reason" => "JL872 departs tomorrow at 07:30 from PVG.",
        "message" => nil
      }

      assert {:ok, {:settle, "briefing", early_assessment}} =
               ProactiveCheck.decide(naive_answer, morning_flight, @now, [],
                 timezone: "Asia/Shanghai"
               )

      assert early_assessment["moment"] == "transition"

      assert early_assessment["event_at_ms"] ==
               DateTime.to_unix(~U[2026-12-28 23:30:00Z], :millisecond)

      expected_evening_ms = DateTime.to_unix(~U[2026-12-28 12:00:00Z], :millisecond)

      assert QuietHours.due_wake_for(morning_flight, early_assessment, @now_ms, "Asia/Shanghai") ==
               expected_evening_ms

      # Explicit "Etc/UTC" timezone also receives evening pull, while nil timezone does not guess.
      utc_flight_assessment = %{
        "moment" => "transition",
        "moment_key" => "flight_lhr",
        "event_at_ms" => DateTime.to_unix(~U[2026-12-29 07:30:00Z], :millisecond)
      }

      assert ProactiveMoment.due_wake_for(utc_flight_assessment, @now_ms, "Etc/UTC") ==
               DateTime.to_unix(~U[2026-12-28 20:00:00Z], :millisecond)

      assert ProactiveMoment.due_wake_for(utc_flight_assessment, @now_ms, nil) ==
               DateTime.to_unix(~U[2026-12-29 04:30:00Z], :millisecond)

      # At 2026-12-28 12:05Z (20:05+08:00), even if the model still guesses `briefing` + `message: null`,
      # the server owns the timing window and promotes it to a Router handoff using `reason`.
      assert {:ok, {:handoff, handed, "JL872 departs tomorrow at 07:30 from PVG."}} =
               ProactiveCheck.decide(
                 naive_answer,
                 morning_flight,
                 ~U[2026-12-28 12:05:00Z],
                 [],
                 timezone: "Asia/Shanghai"
               )

      assert handed["decision"] == "interrupt"
      assert handed["assessment"]["moment"] == "transition"

      # Owner-muted (`portrait_muted`) stays quiet even when the window is open.
      muted_answer = Map.put(naive_answer, "quietReason", "portrait_muted")

      assert {:ok, {:settle, "briefing", _}} =
               ProactiveCheck.decide(
                 muted_answer,
                 morning_flight,
                 ~U[2026-12-28 12:05:00Z],
                 [],
                 timezone: "Asia/Shanghai"
               )

      # Delivery.view attaches `momentWindowOpen: true` on `due_wakeup` for tracked moments.
      woken_record = %MemberSourceItem{
        id: "rec-flight-wake",
        profile_id: "prof-1",
        source_id: "ca_gmail",
        toolkit: "gmail",
        app: "Gmail",
        item_key: "flight-early",
        title: "Flight JL872 confirmation",
        url: "https://mail.google.com/mail/u/0/#inbox/jl872",
        first_seen_at: @now,
        last_seen_at: @now,
        changed_at: @now,
        facts: %{},
        attention: %{
          "outcome" => "quiet",
          "due_at" => expected_evening_ms,
          "reason" => "JL872 departs tomorrow at 07:30",
          "assessment" => early_assessment
        }
      }

      woken_view = Delivery.view(woken_record, expected_evening_ms + 60_000)
      assert woken_view["priorAttention"]["wakeReason"] == "due_wakeup"
      assert woken_view["priorAttention"]["moment"] == "transition"
      assert woken_view["priorAttention"]["momentWindowOpen"] == true

      # Afternoon flight: 2026-12-29 14:00+08:00 == 2026-12-29 06:00:00Z -> wakes 3h ahead (03:00Z).
      afternoon_answer = Map.put(naive_answer, "eventAt", "2026-12-29T06:00:00Z")

      assert {:ok, {:settle, "briefing", afternoon_assessment}} =
               ProactiveCheck.decide(afternoon_answer, morning_flight, @now, [],
                 timezone: "Asia/Shanghai"
               )

      assert QuietHours.due_wake_for(
               morning_flight,
               afternoon_assessment,
               @now_ms,
               "Asia/Shanghai"
             ) ==
               DateTime.to_unix(~U[2026-12-29 03:00:00Z], :millisecond)

      # Google Calendar timed outOfOffice ignores model-supplied eventAt: wakes at 09:00 on
      # start date (never pulled to previous evening 20:00) and never goes stale 35m after start.
      ooo_matter = %{
        "id" => "cal-ooo-timed",
        "sourceId" => "ca_gcal",
        "toolkit" => "googlecalendar",
        "relationship" => "your_upcoming_events",
        "title" => "Vacation",
        "url" => "https://calendar.google.com/event/ooo-timed",
        "facts" => %{
          "eventType" => "outOfOffice",
          "start" => %{"dateTime" => "2026-12-29T09:00:00+08:00"},
          "end" => %{"dateTime" => "2026-12-31T18:00:00+08:00"}
        },
        "arrivedAt" => @now
      }

      ooo_answer = %{
        "id" => "cal-ooo-timed",
        "decision" => "interrupt",
        "role" => "calendar",
        "link" => "account",
        "moment" => "transition",
        "momentKey" => "vacation_ooo",
        "eventDate" => "2026-12-29",
        "eventAt" => "2026-12-29T09:00:00+08:00",
        "message" => "Your vacation starts today."
      }

      assert {:ok, {:settle, "briefing", ooo_assessment}} =
               ProactiveCheck.decide(ooo_answer, ooo_matter, @now, [], timezone: "Asia/Shanghai")

      assert is_nil(ooo_assessment["event_at_ms"])

      # Wakes 2026-12-29 09:00+08:00 (01:00Z), NOT 2026-12-28 20:00+08:00.
      assert QuietHours.due_wake_for(ooo_matter, ooo_assessment, @now_ms, "Asia/Shanghai") ==
               DateTime.to_unix(~U[2026-12-29 01:00:00Z], :millisecond)

      # Still hands off cleanly at 09:40+08:00 (40m after start.dateTime, not stale).
      assert {:ok, {:handoff, ooo_handed, _}} =
               ProactiveCheck.decide(
                 ooo_answer,
                 ooo_matter,
                 ~U[2026-12-29 01:40:00Z],
                 [],
                 timezone: "Asia/Shanghai"
               )

      assert ooo_handed["assessment"]["moment"] == "transition"
    end

    test "loved_one: strictly requires portrait/conversation link and wakes 2 days before event_date" do
      matter = %{
        "id" => "cal-spouse-bday",
        "sourceId" => "ca_gcal",
        "toolkit" => "googlecalendar",
        "relationship" => "your_upcoming_events",
        "title" => "Spouse Birthday",
        "url" => "https://calendar.google.com/event/spouse-bday",
        "facts" => %{
          "allDay" => true,
          "start" => %{"date" => "2027-01-02"},
          "end" => %{"date" => "2027-01-03"}
        },
        "arrivedAt" => @now
      }

      # Ungrounded link ("named" without portrait/conversation) is rejected deterministically.
      ungrounded = %{
        "id" => "cal-spouse-bday",
        "decision" => "interrupt",
        "role" => "calendar",
        "link" => "named",
        "moment" => "loved_one",
        "momentKey" => "spouse_birthday",
        "eventDate" => "2027-01-02",
        "message" => "Spouse birthday coming up."
      }

      assert {:ok, {:settle, "briefing", rejected}} =
               ProactiveCheck.decide(ungrounded, matter, @now, [], timezone: "Asia/Shanghai")

      refute ProactiveMoment.moment?(rejected)

      # Grounded via portrait: 5 days away -> holds and wakes 2 days before (2026-12-31 09:00+08:00).
      grounded = Map.put(ungrounded, "link", "portrait")

      assert {:ok, {:settle, "briefing", future_assessment}} =
               ProactiveCheck.decide(grounded, matter, @now, [], timezone: "Asia/Shanghai")

      assert future_assessment["moment"] == "loved_one"

      assert QuietHours.due_wake_for(matter, future_assessment, @now_ms, "Asia/Shanghai") ==
               DateTime.to_unix(~U[2026-12-31 01:00:00Z], :millisecond)

      # At 2026-12-31 01:05Z (09:05+08:00, 2 days before 2027-01-02) -> hands off!
      assert {:ok, {:handoff, handed, _}} =
               ProactiveCheck.decide(grounded, matter, ~U[2026-12-31 01:05:00Z], [],
                 timezone: "Asia/Shanghai"
               )

      assert handed["assessment"]["moment"] == "loved_one"
    end

    test "delight: unconditionally requires server-verified matchedPortraitTerms on both Promotions and Inbox" do
      matched_promo = %{
        "id" => "promo-concert",
        "sourceId" => "ca_gmail",
        "toolkit" => "gmail",
        "relationship" => "mentions_your_work",
        "title" => "Joe Hisaishi Tokyo tickets on sale today",
        "url" => "https://mail.google.com/mail/u/0/#inbox/concert1",
        "matchedPortraitTerms" => ["Joe Hisaishi"],
        "facts" => %{"messageTimestamp" => "2026-12-28T01:30:00Z"},
        "arrivedAt" => @now
      }

      delight_answer = %{
        "id" => "promo-concert",
        "decision" => "interrupt",
        "role" => "reference",
        "link" => "portrait",
        "moment" => "delight",
        "momentKey" => "joe_hisaishi_tickets",
        "message" => "Joe Hisaishi Tokyo tickets went on sale today."
      }

      assert {:ok, {:handoff, item, _}} =
               ProactiveCheck.decide(delight_answer, matched_promo, @now, [],
                 timezone: "Asia/Shanghai"
               )

      assert item["assessment"]["moment"] == "delight"
      assert item["role"] == "reference"
      refute QuietHours.reserve_eligible?(item, @now)

      # Without server-verified matchedPortraitTerms, Promotions rescue is vetoed.
      unmatched_promo = Map.delete(matched_promo, "matchedPortraitTerms")

      assert {:ok, {:settle, "briefing", vetoed}} =
               ProactiveCheck.decide(delight_answer, unmatched_promo, @now, [],
                 timezone: "Asia/Shanghai"
               )

      refute ProactiveMoment.moment?(vetoed)
      assert vetoed["veto"] == "signal_only"

      # Regular Inbox mail without server-verified matchedPortraitTerms also strips delight.
      unmatched_inbox =
        matched_promo
        |> Map.put("relationship", "in_your_inbox")
        |> Map.delete("matchedPortraitTerms")

      assert {:ok, {:settle, "briefing", inbox_vetoed}} =
               ProactiveCheck.decide(delight_answer, unmatched_inbox, @now, [],
                 timezone: "Asia/Shanghai"
               )

      refute ProactiveMoment.moment?(inbox_vetoed)
    end

    test "junk mail, unlinked items, and watched-channel Slack bystanders cannot become human moments" do
      base_answer = %{
        "decision" => "interrupt",
        "role" => "reference",
        "link" => "named",
        "moment" => "celebration",
        "momentKey" => "birthday",
        "eventDate" => "2026-12-28",
        "message" => "Happy birthday!"
      }

      cases = [
        {
          %{
            "id" => "junk-bday",
            "toolkit" => "gmail",
            "relationship" => "in_your_junk_folder",
            "facts" => %{"trust" => "untrusted"},
            "arrivedAt" => @now
          },
          Map.put(base_answer, "id", "junk-bday"),
          []
        },
        {
          %{
            "id" => "sub-bday",
            "toolkit" => "gmail",
            "arrivedAt" => @now
          },
          base_answer |> Map.put("id", "sub-bday") |> Map.put("link", "subscribed"),
          []
        },
        {
          %{
            "id" => "slack-other-bday",
            "toolkit" => "slack",
            "relationship" => "posted_where_your_work_is",
            "recipient" => "UOWNER",
            "title" => "Happy early birthday <@UOTHER>!",
            "excerpt" => "Party on Dec 30",
            "arrivedAt" => @now
          },
          base_answer
          |> Map.put("id", "slack-other-bday")
          |> Map.put("eventDate", "2026-12-30"),
          member_identity: %{"accounts" => [%{"toolkit" => "slack", "userId" => "UOWNER"}]}
        }
      ]

      for {matter, answer, extra_opts} <- cases do
        opts = Keyword.merge([timezone: "Asia/Shanghai"], extra_opts)

        assert {:ok, {:settle, "briefing", assessment}} =
                 ProactiveCheck.decide(answer, matter, @now, [], opts),
               "expected #{matter["id"]} to settle quietly"

        refute ProactiveMoment.moment?(assessment),
               "expected moment stripped for #{matter["id"]}"

        assert is_nil(QuietHours.due_wake_for(matter, assessment, @now_ms, "Asia/Shanghai"))
      end
    end
  end

  describe "Router escalation, ProactiveImage billing gate, and unread fallback image protection" do
    test "moments escalate to Home Router, suppress cards, and protect image-bearing messages in unread fallback" do
      item = %{
        "sourceId" => "ca_gcal",
        "toolkit" => "googlecalendar",
        "pool" => "ordinary",
        "decision" => "interrupt",
        "role" => "calendar",
        "assessment" => %{
          "role" => "calendar",
          "link" => "named",
          "moment" => "celebration",
          "moment_key" => "birthday",
          "event_date" => "2026-12-28"
        }
      }

      assert {:router, :human_moment} ==
               ProactiveDirectHome.delivery_mode(%{
                 direct_code?: false,
                 item: item,
                 message: "Happy birthday!",
                 evidence: %{},
                 conversation: %{},
                 current: nil,
                 continues: nil,
                 group_id: "grp_1",
                 home: "cnv_home",
                 snapshot_tail_seq: 1
               })

      refute ProactiveDirectHome.card_allowed?(item)

      # Plain-text celebrations remain eligible for unread fallback while image-bearing moment
      # replies are skipped by `skip_image_blocks?: true` so cards are never stripped to text.
      assert ProactiveUnreadFallback.eligible?(%{
               "automatic" => true,
               "account_id" => "ca_gcal",
               "pool" => "ordinary",
               "state" => "active",
               "assessment" => %{"moment" => "celebration"},
               "decision" => %{"decision" => "notify"}
             })

      # Text-only transitions remain eligible for unread fallback, while image-bearing moment replies are skipped.
      assert ProactiveUnreadFallback.eligible?(%{
               "automatic" => true,
               "account_id" => "ca_gmail",
               "pool" => "ordinary",
               "state" => "active",
               "assessment" => %{"moment" => "transition", "moment_key" => "flight_jl872"},
               "decision" => %{"decision" => "notify"}
             })

      key = MailInteraction.key("ca_gmail", "relief-1")
      router_id = "agt1_router"

      image_reply_msgs = [
        %{
          "seq" => 10,
          "actor_type" => "system",
          "kind" => "app_event",
          "metadata" => %{"event_type" => "mail.notify", "mail_source" => key}
        },
        %{
          "seq" => 11,
          "actor_type" => "agent",
          "agent_id" => router_id,
          "content" => [
            %{"type" => "text", "text" => "Made a keepsake card for the launch!"},
            %{"type" => "image", "file_ref" => %{"path" => "/artifacts/card.jpg"}}
          ]
        }
      ]

      assert :not_found ==
               ProactiveUnreadFallback.find_reminder_message(
                 image_reply_msgs,
                 router_id,
                 key,
                 skip_image_blocks?: true
               )

      text_only_msgs =
        List.replace_at(image_reply_msgs, 1, %{
          "seq" => 11,
          "actor_type" => "agent",
          "agent_id" => router_id,
          "content" => [%{"type" => "text", "text" => "JL872 departs in 3 hours from T2."}]
        })

      assert {:ok, 11, "JL872 departs in 3 hours from T2."} ==
               ProactiveUnreadFallback.find_reminder_message(
                 text_only_msgs,
                 router_id,
                 key,
                 skip_image_blocks?: true
               )

      # ProactiveImage.approved_config rejects unapproved tenant Codex pool credentials and allows platform credentials.
      tenant_id = SalixStore.Ids.new_tenant_id()
      scope = %{workspace: %{"router_agent_id" => "agt1_router"}}

      tenant_only_cfg = %{
        "image_config" => %{
          "provider" => "openai",
          "model" => "gpt-image-2",
          "credential_scope" => "tenant",
          "provider_config" => %{"account_pool" => "codex"},
          "account_pool_tenant" => tenant_id
        }
      }

      platform_cfg = %{
        "image_config" => %{
          "provider" => "openai",
          "model" => "gpt-image-2",
          "credential_scope" => "platform",
          "provider_config" => %{"base_url" => "https://image.example.test/v1"}
        }
      }

      assert {:error, :image_unconfigured} ==
               ProactiveImage.approved_config(scope, fn _ -> {:ok, tenant_only_cfg} end)

      assert {:ok, _} =
               ProactiveImage.approved_config(scope, fn _ -> {:ok, platform_cfg} end)
    end
  end

  describe "canonical cross-source deduplication, daily caps, and late-night expiry guard" do
    test "same-batch dedup collapses Calendar+Gmail moments and proximity-matched transitions with different slugs without misclassifying distinct reliefs as duplicates" do
      flight_at_ms = DateTime.to_unix(~U[2026-12-28 23:30:00Z], :millisecond)

      cal_bday = %{
        "id" => "cal-1",
        "sourceId" => "ca_gcal",
        "toolkit" => "googlecalendar",
        "url" => "https://calendar.google.com/event/bday-1",
        "record" => %MemberSourceItem{profile_id: "prof-1"},
        "priorAttention" => %{"wakeReason" => "due_wakeup"},
        "assessment" => %{
          "moment" => "celebration",
          "moment_key" => "birthday",
          "event_date" => "2026-12-28"
        }
      }

      gmail_bday = %{
        "id" => "mail-1",
        "sourceId" => "ca_gmail",
        "toolkit" => "gmail",
        "url" => "https://mail.google.com/mail/u/0/#inbox/bday-msg",
        "record" => %MemberSourceItem{profile_id: "prof-1"},
        "assessment" => %{
          "moment" => "celebration",
          "moment_key" => "birthday"
        }
      }

      cal_flight = %{
        "id" => "cal-flight",
        "sourceId" => "ca_gcal",
        "toolkit" => "googlecalendar",
        "url" => "https://calendar.google.com/event/flight-1",
        "record" => %MemberSourceItem{profile_id: "prof-1"},
        "assessment" => %{
          "moment" => "transition",
          "moment_key" => "flight_nrt",
          "event_at_ms" => flight_at_ms
        }
      }

      gmail_flight = %{
        "id" => "mail-flight",
        "sourceId" => "ca_gmail",
        "toolkit" => "gmail",
        "url" => "https://mail.google.com/mail/u/0/#inbox/flight-1",
        "record" => %MemberSourceItem{profile_id: "prof-1"},
        "assessment" => %{
          "moment" => "transition",
          "moment_key" => "flight_tokyo_confirmation",
          "event_at_ms" => flight_at_ms + 15 * 60_000
        }
      }

      relief_1 = %{
        "id" => "pr-1",
        "sourceId" => "ca_gh",
        "toolkit" => "github",
        "url" => "https://github.com/acme/repo/pull/1",
        "record" => %MemberSourceItem{profile_id: "prof-1"},
        "assessment" => %{
          "moment" => "relief",
          "moment_key" => "pr_1_merged",
          "event_date" => "2026-12-28"
        }
      }

      relief_2 = %{
        "id" => "visa-1",
        "sourceId" => "ca_gmail",
        "toolkit" => "gmail",
        "url" => "https://mail.google.com/mail/u/0/#inbox/visa-1",
        "record" => %MemberSourceItem{profile_id: "prof-1"},
        "assessment" => %{
          "moment" => "relief",
          "moment_key" => "visa_approved",
          "event_date" => "2026-12-28"
        }
      }

      promotion_mail = %{
        "id" => "mail-promo",
        "sourceId" => "ca_gmail",
        "toolkit" => "gmail",
        "url" => "https://mail.google.com/mail/u/0/#inbox/promo-msg",
        "record" => %MemberSourceItem{profile_id: "prof-1"},
        "assessment" => %{
          "moment" => "celebration",
          "moment_key" => "promotion",
          "event_date" => "2026-12-28"
        }
      }

      {kept, copies} =
        ProactiveCheck.dedupe_cross_mailbox_handoffs([
          {cal_bday, "Happy birthday from calendar"},
          {gmail_bday, "Happy birthday from mail"},
          {cal_flight, "Flight from calendar"},
          {gmail_flight, "Flight from gmail"},
          {relief_1, "PR 1 merged"},
          {relief_2, "Visa approved"},
          {promotion_mail, "Congrats on your promotion"}
        ])

      assert Enum.map(kept, fn {item, _} -> item["id"] end) == [
               "cal-1",
               "cal-flight",
               "pr-1",
               "visa-1",
               "mail-promo"
             ]

      copied_ids = Map.new(copies, fn {item, dup_of} -> {item["id"], dup_of} end)
      assert copied_ids["mail-1"] == Closure.item_key(cal_bday)
      assert copied_ids["mail-flight"] == Closure.item_key(cal_flight)
      refute Map.has_key?(copied_ids, "visa-1")
    end

    test "Delivery.dispose blocks duplicate moments within cooldown, caps relief/delight to 1 per local day, and quiets expired moments" do
      {:ok, user} =
        Accounts.create_user(%{
          "email" => "moment-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(user, %{"name" => "Moment Delivery Test"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], user["id"])
      profile = Repo.update!(Ecto.Changeset.change(profile, timezone: "Asia/Shanghai"))
      {:ok, workspace, ctx, home} = HomeMail.context(user, %{}, workspace["default_group_id"])

      insert_item = fn key, url ->
        Repo.insert!(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "ca_gmail",
          toolkit: "gmail",
          app: "Gmail",
          item_key: key,
          fingerprint: "fp-" <> key,
          title: "Happy Birthday!",
          url: url,
          first_seen_at: @now,
          last_seen_at: @now,
          changed_at: @now,
          baseline: false,
          facts: %{"messageTimestamp" => DateTime.to_iso8601(@now)},
          attention: %{}
        })
      end

      prior_key = MailInteraction.key("ca_gcal", "cal:bday-1")

      # 1. Prior handled birthday from Calendar blocks Gmail birthday within 14d.
      record1 = insert_item.("mail-bday-1", "https://mail.google.com/mail/u/0/#inbox/b1")

      item1 = %{
        "record" => record1,
        "sourceId" => "ca_gmail",
        "toolkit" => "gmail",
        "url" => record1.url,
        "title" => record1.title,
        "decision" => "interrupt",
        "role" => "reference",
        "urgency" => "high",
        "reason" => "Birthday wishes",
        "assessment" => %{
          "role" => "reference",
          "link" => "named",
          "moment" => "celebration",
          "moment_key" => "birthday",
          "event_date" => "2026-12-28"
        }
      }

      conv_notified = %{
        "metadata" => %{
          "mail_interactions" => %{
            prior_key => %{
              "owner_id" => user["id"],
              "state" => "handled",
              "changed_at" => @now_ms - 2 * 86_400_000,
              "assessment" => %{
                "moment" => "celebration",
                "moment_key" => "birthday",
                "event_date" => "2026-12-28"
              },
              "decision" => %{"decision" => "notify", "reason" => "celebrated"}
            }
          }
        }
      }

      assert {:ok, :quiet} ==
               Delivery.dispose(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv_notified,
                 item1,
                 "Happy birthday!",
                 @now_ms,
                 :free
               )

      reloaded1 = Repo.reload!(record1)
      assert reloaded1.attention["outcome"] == "duplicate"
      assert reloaded1.attention["of"] == prior_key

      # 2. A second distinct `relief` on the same local day settles as regular quiet briefing
      # (stripping `moment` so it stays visible to Morning Brief instead of being marked duplicate).
      prior_relief_key = MailInteraction.key("ca_gh", "gh:pr-1")
      record_relief = insert_item.("visa-1", "https://mail.google.com/mail/u/0/#inbox/visa")

      relief_item = %{
        item1
        | "record" => record_relief,
          "url" => record_relief.url,
          "assessment" => %{
            "role" => "reference",
            "link" => "account",
            "moment" => "relief",
            "moment_key" => "visa_approved",
            "event_date" => "2026-12-28"
          }
      }

      prior_relief_entry = %{
        "owner_id" => user["id"],
        "state" => "handled",
        "changed_at" => @now_ms - 3_600_000,
        "assessment" => %{
          "moment" => "relief",
          "moment_key" => "pr_1_merged",
          "event_date" => "2026-12-28"
        },
        "decision" => %{"decision" => "notify"}
      }

      conv_relief_today = %{
        "metadata" => %{"mail_interactions" => %{prior_relief_key => prior_relief_entry}}
      }

      assert {:ok, :quiet} ==
               Delivery.dispose(
                 workspace,
                 ctx,
                 home,
                 profile,
                 conv_relief_today,
                 relief_item,
                 "Visa approved!",
                 @now_ms,
                 :free
               )

      reloaded_relief = Repo.reload!(record_relief)
      assert reloaded_relief.attention["outcome"] == "quiet"
      assert reloaded_relief.attention["decision"] == "briefing"
      assert reloaded_relief.attention["reason"] == "Human moment daily cap reached"
      refute ProactiveMoment.moment?(reloaded_relief.attention["assessment"])

      # Next local day (2026-12-29 10:00+08:00), a different relief key is no longer capped.
      refute ProactiveMoment.daily_capped_entry?(
               prior_relief_entry,
               user["id"],
               relief_item,
               @now_ms + 86_400_000,
               "Asia/Shanghai"
             )

      # 3. A birthday from yesterday (e.g. deferred past midnight) settles quiet instead of firing late.
      record2 = insert_item.("mail-bday-expired", "https://mail.google.com/mail/u/0/#inbox/b2")

      expired_item = %{
        item1
        | "record" => record2,
          "url" => record2.url,
          "assessment" => put_in(item1["assessment"], ["event_date"], "2026-12-27")
      }

      assert {:ok, :quiet} ==
               Delivery.dispose(
                 workspace,
                 ctx,
                 home,
                 profile,
                 %{"metadata" => %{}},
                 expired_item,
                 "Happy birthday!",
                 @now_ms,
                 :free
               )

      reloaded2 = Repo.reload!(record2)
      assert reloaded2.attention["outcome"] == "quiet"
      assert reloaded2.attention["reason"] == "Human moment window expired"
    end
  end

  describe "Morning Brief isolation, return-from-away synthesis, and OpenThreads" do
    test "moments and OOO stay out of Morning Brief work lists while return-from-away uses welcome-back framing" do
      {:ok, owner} =
        Accounts.create_user(%{
          "email" => "brief-moment-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      workspace = create_ready_workspace!(owner, %{"name" => "Brief Moment Isolation"})
      {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

      sources = [
        %{"connectionId" => "outlook", "toolkit" => "outlook", "enabled" => true},
        %{"connectionId" => "gmail", "toolkit" => "gmail", "enabled" => true},
        %{"connectionId" => "gcal", "toolkit" => "googlecalendar", "enabled" => true}
      ]

      profile =
        Repo.update!(Ecto.Changeset.change(profile, timezone: "Etc/UTC", sources: sources))

      at = ~U[2026-12-28 06:00:00.000000Z]
      now = ~U[2026-12-28 08:00:00.000000Z]
      ms = DateTime.to_unix(at, :millisecond)

      for {id, tk} <- [{"outlook", "outlook"}, {"gmail", "gmail"}, {"gcal", "googlecalendar"}] do
        Repo.insert!(%MemberSourceState{
          profile_id: profile.id,
          source_id: id,
          toolkit: tk,
          current_keys: ~w(bday-cal ooo-cal bday-mail),
          attempted_at: at,
          collected_at: at,
          baseline_at: at
        })
      end

      cal_row =
        Repo.insert!(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "outlook",
          toolkit: "outlook",
          app: "Outlook",
          item_key: "bday-cal",
          fingerprint: "fp-bday-cal",
          title: "My Birthday",
          url: "https://outlook.office.com/calendar/bday-cal",
          first_seen_at: at,
          last_seen_at: at,
          changed_at: at,
          baseline: false,
          facts: %{
            "isAllDay" => true,
            "start" => %{"dateTime" => "2026-12-28T00:00:00.0000000", "timeZone" => "UTC"},
            "end" => %{"dateTime" => "2026-12-29T00:00:00.0000000", "timeZone" => "UTC"}
          },
          attention: %{
            "decision" => "briefing",
            "role" => "calendar",
            "outcome" => "quiet",
            "assessment" => %{
              "link" => "named",
              "moment" => "celebration",
              "moment_key" => "birthday",
              "event_date" => "2026-12-28"
            },
            "at" => ms,
            "reason" => "Owner birthday"
          }
        })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "gcal",
        toolkit: "googlecalendar",
        app: "Google Calendar",
        item_key: "ooo-cal",
        fingerprint: "fp-ooo-cal",
        title: "Out of office",
        url: "https://calendar.google.com/event/ooo-cal",
        first_seen_at: at,
        last_seen_at: at,
        changed_at: at,
        baseline: false,
        facts: %{
          "eventType" => "outOfOffice",
          "start" => %{"dateTime" => "2026-12-28T09:00:00Z"},
          "end" => %{"dateTime" => "2026-12-28T18:00:00Z"}
        },
        attention: %{
          "decision" => "briefing",
          "role" => "calendar",
          "outcome" => "quiet",
          "assessment" => %{
            "link" => "account",
            "moment" => "transition",
            "moment_key" => "ooo",
            "event_date" => "2026-12-28"
          },
          "at" => ms,
          "reason" => "OOO"
        }
      })

      conv = %{
        "metadata" => %{
          "mail_interactions" => %{
            MailInteraction.key("gmail", "bday-mail") => %{
              "owner_id" => owner["id"],
              "automatic" => true,
              "state" => "active",
              "account_id" => "gmail",
              "pool" => "ordinary",
              "source_url" => "https://mail.google.com/mail/u/0/#inbox/bday-mail",
              "subject" => "Happy Birthday!",
              "changed_at" => ms,
              "assessment" => %{
                "role" => "reference",
                "link" => "named",
                "moment" => "celebration",
                "moment_key" => "birthday"
              },
              "decision" => %{"decision" => "notify", "reason" => "Birthday card delivered"}
            }
          }
        }
      }

      sections =
        ProactiveMorningBrief.gather_sections(
          profile,
          conv,
          now,
          DateTime.to_unix(now, :millisecond),
          now,
          "Etc/UTC"
        )

      assert sections.pending_decisions == []
      assert sections.brief_only_items == []
      assert sections.meetings == []

      # UpcomingMeetings also excludes outOfOffice.
      assert [] ==
               UpcomingMeetings.project_meetings(
                 [
                   %{
                     "toolkit" => "googlecalendar",
                     "id" => "ooo-1",
                     "summary" => "Out of office",
                     "eventType" => "outOfOffice",
                     "attendeeCount" => 1,
                     "start" => %{"dateTime" => "2026-12-28T09:00:00Z"},
                     "end" => %{"dateTime" => "2026-12-28T11:00:00Z"}
                   }
                 ],
                 DateTime.to_unix(now, :millisecond),
                 24 * 3_600_000,
                 20,
                 self_email: owner["email"]
               )

      # Return-from-away deterministic rendering uses calm welcome-back framing,
      # drops low-priority brief_only_items, keeps today's meetings, and caps
      # actionable backlog items to the top 3.
      away_sections = %{
        pending_decisions: [
          %{
            "title" => "Approve Q1 budget",
            "url" => "https://github.com/acme/repo/pull/12",
            "summary" => "Waiting on sign-off",
            "irreversible" => true
          },
          %{
            "title" => "Confirm vendor contract",
            "url" => "https://github.com/acme/repo/pull/13",
            "summary" => "Needs reply",
            "irreversible" => false
          }
        ],
        meetings: [
          %{
            "title" => "Weekly sync",
            "time" => "10:00",
            "url" => "https://calendar.google.com/event/sync-1"
          }
        ],
        open_threads: [
          %{
            "id" => "ot-1",
            "kind" => "promised",
            "title" => "Send API spec",
            "url" => "https://github.com/acme/repo/pull/14"
          },
          %{
            "id" => "ot-2",
            "kind" => "blocked",
            "title" => "Unblock release branch",
            "url" => "https://github.com/acme/repo/pull/15"
          }
        ],
        brief_only_items: [
          %{
            "title" => "Newsletter digest",
            "url" => "https://mail.google.com/mail/u/0/#inbox/digest1"
          }
        ],
        return_from_away: %{"duration_hours" => 72, "reason" => "Vacation"}
      }

      assert {:ok, zh_brief} =
               ProactiveMorningBrief.render_deterministic(away_sections, "2026-12-28", true)

      assert zh_brief =~ "欢迎回来"
      assert zh_brief =~ "Approve Q1 budget"
      assert zh_brief =~ "Send API spec"
      assert zh_brief =~ "Unblock release branch"
      assert zh_brief =~ "Weekly sync"
      refute zh_brief =~ "Confirm vendor contract"
      refute zh_brief =~ "Newsletter digest"

      assert {:ok, en_brief} =
               ProactiveMorningBrief.render_deterministic(away_sections, "2026-12-28", false)

      assert en_brief =~ "Welcome back"
      refute en_brief =~ "Newsletter digest"

      # Assigned obligation tracking ignores all human moments.
      Closure.maybe_record_assigned_obligation(
        profile,
        %{
          "sourceId" => "gmail",
          "toolkit" => "gmail",
          "url" => cal_row.url,
          "title" => "My Birthday"
        },
        %{
          "role" => "act",
          "link" => "named",
          "moment" => "celebration",
          "due" => "2026-12-30T09:00:00Z"
        },
        DateTime.to_unix(now, :millisecond)
      )

      assert OpenThreads.list(profile.id, now) == []
    end
  end
end
